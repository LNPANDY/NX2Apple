import Foundation
import NXCore
import SwitchSaveSync

/// Live multi-device save status refresh per game (CODE-02 unified cloud state + CODE-09 per-device auth generation guard).
@MainActor
extension SwitchSyncStore {
    private struct ObservedMetadataPatch: Sendable {
        let scope: SwitchSyncScope
        let switchHash: String?
        let cloudHash: String?
        let switchSaved: Date?
        let files: Int
        let bytes: UInt64
        let hasDeviceSave: Bool
        let hasSizeRecord: Bool
    }

    @discardableResult
    package func refreshTitle(
        _ titleID: String,
        localSave: URL,
        cloudFile: URL?,
        slot: Int = 1,
        includeDevice: Bool,
        cloudConfigInvalidReason: String? = nil,
        coalesceIfInFlight: Bool = false
    ) -> Task<Void, Never> {
        let upper = titleID.uppercased()
        let scopeKey = RefreshScopeKey(
            titleID: upper,
            localSavePath: localSave.standardizedFileURL.path,
            cloudFilePath: cloudFile?.standardizedFileURL.path,
            slot: max(1, slot),
            includeDevice: includeDevice,
            cloudConfigInvalidReason: cloudConfigInvalidReason
        )
        // R3-04: Coalesce passive-beacon read-only refreshes sharing the same `(title, scope)` instead of bumping generation and killing the active query.
        // Let the current result land before deciding whether to run a follow-up.
        if coalesceIfInFlight,
           let existing = inFlightReadRefreshByTitle[upper],
           existing.scope == scopeKey {
            pendingFollowUpRefreshByTitle[upper] = PendingFollowUpRefresh(
                localSave: localSave,
                cloudFile: cloudFile,
                slot: slot,
                includeDevice: includeDevice,
                cloudConfigInvalidReason: cloudConfigInvalidReason
            )
            return existing.task
        }

        let gen = (refreshGenerationByTitle[upper] ?? 0) &+ 1
        refreshGenerationByTitle[upper] = gen
        pendingFollowUpRefreshByTitle.removeValue(forKey: upper)
        let snapshotDevices = devices
        let onlineSnapshot = onlineByID
        let startAuthGens = authGenerationByDevice
        let existingAuthMsgs = authFailureMessageByID
        let existingAuthReasons = authFailureReasonByID
        let rootDir = rootDirectory
        let transport = self.transport
        let localizer = self.localizer
        let cloudFolder: URL? = cloudFile.map { file in
            let parent = file.deletingLastPathComponent()
            if parent.lastPathComponent.caseInsensitiveCompare(upper) == .orderedSame {
                return parent.deletingLastPathComponent()
            }
            return parent
        }

        let task = Task { @MainActor [weak self] in
            let outcome: (
                rows: [SwitchGameDeviceStatus],
                offlineIDs: [String],
                transientResetIDs: [String],
                onlineUpdates: [(String, String, UInt64, Bool)],
                clearedAuthIDs: [String],
                failedAuthByID: [String: (message: String, reason: SwitchAuthFailureReason)],
                metaPatches: [ObservedMetadataPatch],
                pinnedUIDUpdated: Bool
            ) = await Task.detached(priority: .userInitiated) { [weak self] in
                let reg = try? self?.registryForSaveOperations(at: rootDir)
                let localScan = CloudSaveCheck.localSave(save: localSave, includeDevice: includeDevice)
                let localHash = localScan?.hash
                let localSaved = localScan?.saved

                let cloudState = SwitchSyncBridge.inspectCloudState(
                    cloudFolder: cloudFolder,
                    cloudConfigInvalidReason: cloudConfigInvalidReason,
                    titleID: upper,
                    slot: slot,
                    downloadTimeout: 0.0
                )
                let usingCloudCompare = cloudState.isCloudEnabled
                let compareHash: String? = usingCloudCompare ? cloudState.canonicalHash : localHash

                var offlineIDs: [String] = []
                var transientResetIDs: [String] = []
                var onlineUpdates: [(String, String, UInt64, Bool)] = []
                var clearedAuthIDs: [String] = []
                var failedAuthByID: [String: (message: String, reason: SwitchAuthFailureReason)] = [:]
                var metaPatches: [ObservedMetadataPatch] = []
                var pinnedUIDUpdated = false

                func computeConsistency(baseHash: String?, switchHash: String?) -> SwitchSaveConsistency {
                    if usingCloudCompare {
                        switch cloudState {
                        case .corrupt, .placeholder, .unreadable:
                            return .conflict
                        case .absent, .valid, .disabled, .configInvalid:
                            return SwitchSyncBridge.classifyConsistency(
                                localOrCloudHash: compareHash,
                                baseHash: baseHash,
                                switchHash: switchHash
                            )
                        }
                    }
                    return SwitchSyncBridge.classifyConsistency(
                        localOrCloudHash: compareHash,
                        baseHash: baseHash,
                        switchHash: switchHash
                    )
                }

                var rows: [SwitchGameDeviceStatus] = []
                rows.reserveCapacity(snapshotDevices.count)
                for originalDev in snapshotDevices {
                    let lowerID = originalDev.deviceID.lowercased()
                    var dev = originalDev
                    let onlineEntry = onlineSnapshot[lowerID]
                    if let onlineEntry { dev.lastPort = onlineEntry.tcpPort }
                    let host = onlineEntry?.host ?? dev.lastHost

                    if let host, !host.isEmpty {
                        do {
                            let queriedDev = dev
                            let queriedAll: (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem)
                            if let self {
                                queriedAll = try await self.runSerializedDeviceSession(
                                    deviceID: lowerID,
                                    reason: "refresh.\(upper)"
                                ) {
                                    try transport.queryTitleResolvingUID(
                                        device: queriedDev,
                                        host: host,
                                        titleID: upper,
                                        includeDevice: includeDevice,
                                        registry: reg
                                    )
                                }
                            } else {
                                queriedAll = try transport.queryTitleResolvingUID(
                                    device: queriedDev,
                                    host: host,
                                    titleID: upper,
                                    includeDevice: includeDevice,
                                    registry: reg
                                )
                            }
                            let resolvedUID = queriedAll.resolvedUID
                            if !resolvedUID.isEmpty && dev.preferredUserUID?.lowercased() != resolvedUID.lowercased() {
                                dev.preferredUserUID = resolvedUID
                                if let reg {
                                    try reg.updatePreferredUserUID(resolvedUID, forDeviceID: dev.deviceID)
                                }
                                pinnedUIDUpdated = true
                            }
                            let scope = SwitchSyncScope(
                                deviceID: dev.deviceID,
                                titleID: upper,
                                userUID: dev.preferredUserUID ?? "",
                                slot: slot,
                                includeDevice: includeDevice,
                                cloudFileURL: cloudFile
                            )
                            let cached = reg?.loadRelayMetadata(scope: scope)
                            let baseHash = usingCloudCompare ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash
                            let queried = (response: queriedAll.response, item: queriedAll.item)
                            clearedAuthIDs.append(lowerID)
                            let isBusy = queried.item.busy || !queried.response.runningTitle.isEmpty
                            let hasQueryError = !queried.item.error.isEmpty
                            let isPaused = queried.response.paused ?? onlineEntry?.paused ?? false
                            onlineUpdates.append((lowerID, queried.response.runningTitle, queried.response.generation, isPaused))

                            if isBusy || hasQueryError {
                                let preservedHash = cached?.lastSwitchHash
                                rows.append(SwitchGameDeviceStatus(
                                    deviceID: dev.deviceID,
                                    deviceName: dev.displayName(discoveredName: onlineEntry?.deviceName),
                                    model: onlineEntry?.model ?? dev.model,
                                    host: host,
                                    port: onlineEntry?.tcpPort ?? dev.lastPort,
                                    isOnline: true,
                                    isGameBusy: isBusy,
                                    isPaused: isPaused,
                                    runningTitle: queried.response.runningTitle,
                                    switchHash: preservedHash,
                                    cloudHash: cloudState.rawHash,
                                    cloudCanonicalHash: cloudState.canonicalHash,
                                    cloudState: cloudState,
                                    cloudSaved: cloudState.savedDate,
                                    localHash: localHash,
                                    localSaved: localSaved,
                                    switchSaved: cached?.switchSaved,
                                    switchBytes: cached?.bytes ?? 0,
                                    switchFiles: cached?.files ?? 0,
                                    consistency: computeConsistency(baseHash: baseHash, switchHash: preservedHash),
                                    lastSyncDate: cached?.lastSyncDate,
                                    isFromOfflineCache: false,
                                    isFreshQuery: !hasQueryError,
                                    hasBase: !(baseHash ?? "").isEmpty,
                                    resolvedUID: dev.preferredUserUID,
                                    authFailed: false,
                                    errorMessage: hasQueryError ? queried.item.error : nil
                                ))
                                continue
                            }

                            let switchHash = queried.item.hash.isEmpty ? nil : queried.item.hash
                            let savedDate: Date? = {
                                if queried.item.saved > 0 {
                                    return Date(timeIntervalSince1970: TimeInterval(queried.item.saved))
                                }
                                if let switchHash, switchHash == cached?.lastSwitchHash {
                                    return cached?.switchSaved
                                }
                                return nil
                            }()
                            metaPatches.append(ObservedMetadataPatch(
                                scope: scope,
                                switchHash: switchHash,
                                cloudHash: cloudState.rawHash,
                                switchSaved: savedDate,
                                files: Int(queried.item.files),
                                bytes: queried.item.size,
                                hasDeviceSave: queried.item.hasDeviceSave,
                                hasSizeRecord: queried.item.hasSizeRecord
                            ))

                            rows.append(SwitchGameDeviceStatus(
                                deviceID: dev.deviceID,
                                deviceName: dev.displayName(discoveredName: onlineEntry?.deviceName),
                                model: onlineEntry?.model ?? dev.model,
                                host: host,
                                port: onlineEntry?.tcpPort ?? dev.lastPort,
                                isOnline: true,
                                isGameBusy: false,
                                isPaused: isPaused,
                                runningTitle: queried.response.runningTitle,
                                switchHash: switchHash,
                                cloudHash: cloudState.rawHash,
                                cloudCanonicalHash: cloudState.canonicalHash,
                                cloudState: cloudState,
                                cloudSaved: cloudState.savedDate,
                                localHash: localHash,
                                localSaved: localSaved,
                                switchSaved: savedDate,
                                switchBytes: queried.item.size,
                                switchFiles: Int(queried.item.files),
                                consistency: computeConsistency(baseHash: baseHash, switchHash: switchHash),
                                lastSyncDate: cached?.lastSyncDate,
                                isFromOfflineCache: false,
                                isFreshQuery: true,
                                hasBase: !(baseHash ?? "").isEmpty,
                                resolvedUID: dev.preferredUserUID,
                                authFailed: false
                            ))
                            continue
                        } catch {
                            let scope = SwitchSyncScope(
                                deviceID: dev.deviceID,
                                titleID: upper,
                                userUID: dev.preferredUserUID ?? "",
                                slot: slot,
                                includeDevice: includeDevice,
                                cloudFileURL: cloudFile
                            )
                            let cached = reg?.loadRelayMetadata(scope: scope)
                            let baseHash = usingCloudCompare ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash
                            let consistency = computeConsistency(baseHash: baseHash, switchHash: cached?.lastSwitchHash)

                            if Self.isOfflineTransportError(error) {
                                // Distinguish post-connect transient TCP resets (e.g. recv() failed: 54) from explicit connectionFailed:
                                // keep onlineByID inside active UDP beacon TTL for transient resets; mark offline immediately for connectionFailed.
                                if case SwitchSyncError.ioFailed = error {
                                    transientResetIDs.append(lowerID)
                                } else {
                                    offlineIDs.append(lowerID)
                                }
                                rows.append(SwitchGameDeviceStatus(
                                    deviceID: dev.deviceID,
                                    deviceName: dev.deviceName,
                                    model: dev.model,
                                    host: host,
                                    port: dev.lastPort,
                                    isOnline: false,
                                    isGameBusy: false,
                                    isPaused: false,
                                    runningTitle: "",
                                    switchHash: cached?.lastSwitchHash,
                                    cloudHash: cloudState.rawHash,
                                    cloudCanonicalHash: cloudState.canonicalHash,
                                    cloudState: cloudState,
                                    cloudSaved: cloudState.savedDate,
                                    localHash: localHash,
                                    localSaved: localSaved,
                                    switchSaved: cached?.switchSaved,
                                    switchBytes: cached?.bytes ?? 0,
                                    switchFiles: cached?.files ?? 0,
                                    consistency: consistency,
                                    lastSyncDate: cached?.lastSyncDate,
                                    isFromOfflineCache: true,
                                    isFreshQuery: false,
                                    hasBase: !(baseHash ?? "").isEmpty,
                                    resolvedUID: dev.preferredUserUID,
                                    authFailed: existingAuthMsgs[lowerID] != nil,
                                    authFailureReason: existingAuthReasons[lowerID],
                                    errorMessage: existingAuthMsgs[lowerID]
                                ))
                                continue
                            }
                            let formattedErr = Self.formatError(error, localizer: localizer)
                            if let syncErr = error as? SwitchSyncError, let reason = syncErr.authFailureReason {
                                failedAuthByID[lowerID] = (formattedErr, reason)
                                rows.append(SwitchGameDeviceStatus(
                                    deviceID: dev.deviceID,
                                    deviceName: dev.displayName(discoveredName: onlineEntry?.deviceName),
                                    model: onlineEntry?.model ?? dev.model,
                                    host: host,
                                    port: onlineEntry?.tcpPort ?? dev.lastPort,
                                    isOnline: true,
                                    isGameBusy: false,
                                    isPaused: false,
                                    runningTitle: "",
                                    switchHash: cached?.lastSwitchHash,
                                    cloudHash: cloudState.rawHash,
                                    cloudCanonicalHash: cloudState.canonicalHash,
                                    cloudState: cloudState,
                                    cloudSaved: cloudState.savedDate,
                                    localHash: localHash,
                                    localSaved: localSaved,
                                    switchSaved: cached?.switchSaved,
                                    switchBytes: cached?.bytes ?? 0,
                                    switchFiles: cached?.files ?? 0,
                                    consistency: consistency,
                                    lastSyncDate: cached?.lastSyncDate,
                                    isFromOfflineCache: true,
                                    isFreshQuery: false,
                                    hasBase: !(baseHash ?? "").isEmpty,
                                    resolvedUID: dev.preferredUserUID,
                                    authFailed: true,
                                    authFailureReason: reason,
                                    errorMessage: formattedErr
                                ))
                                continue
                            }
                            let isPausedErr: Bool
                            if case SwitchSyncError.paused = error { isPausedErr = true } else { isPausedErr = onlineEntry?.paused ?? false }
                            rows.append(SwitchGameDeviceStatus(
                                deviceID: dev.deviceID,
                                deviceName: dev.displayName(discoveredName: onlineEntry?.deviceName),
                                model: onlineEntry?.model ?? dev.model,
                                host: host,
                                port: onlineEntry?.tcpPort ?? dev.lastPort,
                                isOnline: true,
                                isGameBusy: !(onlineEntry?.runningTitle.isEmpty ?? true),
                                isPaused: isPausedErr,
                                runningTitle: onlineEntry?.runningTitle ?? "",
                                switchHash: cached?.lastSwitchHash,
                                cloudHash: cloudState.rawHash,
                                cloudCanonicalHash: cloudState.canonicalHash,
                                cloudState: cloudState,
                                cloudSaved: cloudState.savedDate,
                                localHash: localHash,
                                localSaved: localSaved,
                                switchSaved: cached?.switchSaved,
                                switchBytes: cached?.bytes ?? 0,
                                switchFiles: cached?.files ?? 0,
                                consistency: consistency,
                                lastSyncDate: cached?.lastSyncDate,
                                isFromOfflineCache: false,
                                isFreshQuery: false,
                                hasBase: !(baseHash ?? "").isEmpty,
                                resolvedUID: dev.preferredUserUID,
                                authFailed: false,
                                errorMessage: formattedErr
                            ))
                            continue
                        }
                    }

                    offlineIDs.append(lowerID)
                    let scope = SwitchSyncScope(
                        deviceID: dev.deviceID,
                        titleID: upper,
                        userUID: dev.preferredUserUID ?? "",
                        slot: slot,
                        includeDevice: includeDevice,
                        cloudFileURL: cloudFile
                    )
                    let cached = reg?.loadRelayMetadata(scope: scope)
                    let baseHash = usingCloudCompare ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash
                    rows.append(SwitchGameDeviceStatus(
                        deviceID: dev.deviceID,
                        deviceName: dev.deviceName,
                        model: dev.model,
                        host: dev.lastHost,
                        port: dev.lastPort,
                        isOnline: false,
                        isGameBusy: false,
                        isPaused: false,
                        runningTitle: "",
                        switchHash: cached?.lastSwitchHash,
                        cloudHash: cloudState.rawHash,
                        cloudCanonicalHash: cloudState.canonicalHash,
                        cloudState: cloudState,
                        cloudSaved: cloudState.savedDate,
                        localHash: localHash,
                        localSaved: localSaved,
                        switchSaved: cached?.switchSaved,
                        switchBytes: cached?.bytes ?? 0,
                        switchFiles: cached?.files ?? 0,
                        consistency: computeConsistency(baseHash: baseHash, switchHash: cached?.lastSwitchHash),
                        lastSyncDate: cached?.lastSyncDate,
                        isFromOfflineCache: true,
                        isFreshQuery: false,
                        hasBase: !(baseHash ?? "").isEmpty,
                        resolvedUID: dev.preferredUserUID,
                        authFailed: existingAuthMsgs[lowerID] != nil,
                        authFailureReason: existingAuthReasons[lowerID],
                        errorMessage: existingAuthMsgs[lowerID]
                    ))
                }
                return (rows, offlineIDs, transientResetIDs, onlineUpdates, clearedAuthIDs, failedAuthByID, metaPatches, pinnedUIDUpdated)
            }.value
            guard let self else { return }
            if self.inFlightReadRefreshByTitle[upper]?.gen == gen {
                self.inFlightReadRefreshByTitle.removeValue(forKey: upper)
            }
            guard self.refreshGenerationByTitle[upper] == gen else { return }
            let currentDeviceMap = Dictionary(
                uniqueKeysWithValues: self.devices.map { ($0.deviceID.lowercased(), $0) }
            )
            let staleDeviceIDs: Set<String> = Set(snapshotDevices.compactMap { previous in
                let key = previous.deviceID.lowercased()
                let endpointUnchanged = DiscoveredSwitch.stillCurrent(onlineSnapshot[key], current: self.onlineByID[key])
                let credentialsUnchanged = currentDeviceMap[key]?.linkKeyHex == previous.linkKeyHex
                return (endpointUnchanged && credentialsUnchanged) ? nil : key
            })
            if !snapshotDevices.isEmpty && staleDeviceIDs.count == snapshotDevices.count {
                return
            }

            if let reg = self.ensureRegistry() {
                for patch in outcome.metaPatches where !staleDeviceIDs.contains(patch.scope.deviceID.lowercased()) {
                    _ = try? reg.updateRelayMetadata(scope: patch.scope) { latest in
                        let previousHash = latest.lastSwitchHash
                        latest.lastSwitchHash = patch.switchHash
                        latest.lastCloudHash = patch.cloudHash
                        latest.switchSaved = patch.switchSaved ?? (previousHash == patch.switchHash ? latest.switchSaved : nil)
                        latest.files = patch.files
                        latest.bytes = patch.bytes
                        latest.hasDeviceSave = patch.hasDeviceSave
                        latest.hasSizeRecord = patch.hasSizeRecord
                    }
                }
                if outcome.pinnedUIDUpdated {
                    self.devices = reg.allDevices()
                }
            }

            for (lowerID, info) in outcome.failedAuthByID where !staleDeviceIDs.contains(lowerID) {
                self.recordDeviceAuthFailure(deviceID: lowerID, message: info.message, reason: info.reason)
            }
            for clearedID in outcome.clearedAuthIDs where !staleDeviceIDs.contains(clearedID) {
                let startedGen = startAuthGens[clearedID] ?? 0
                let currentGen = self.authGenerationByDevice[clearedID] ?? 0
                if startedGen == currentGen {
                    self.authFailureMessageByID.removeValue(forKey: clearedID)
                    self.authFailureReasonByID.removeValue(forKey: clearedID)
                }
            }

            var finalRows: [SwitchGameDeviceStatus] = []
            finalRows.reserveCapacity(outcome.rows.count)
            let currentNow = self.now()
            let previousRowsByID = Dictionary(
                uniqueKeysWithValues: (self.titleStatuses[upper] ?? []).map { ($0.deviceID.lowercased(), $0) }
            )
            for row in outcome.rows {
                let lowerID = row.deviceID.lowercased()
                if staleDeviceIDs.contains(lowerID) {
                    if currentDeviceMap[lowerID] != nil, let existing = previousRowsByID[lowerID] {
                        finalRows.append(existing)
                    }
                } else {
                    finalRows.append(row)
                }
            }
            // Anti-flap guard + R4-02: For transient post-connect resets (ioFailed) inside beaconTTL (11s),
            // keep onlineByID and old display timestamps to avoid false offline/re-wake loops,
            // while clearing `isFreshQuery` to false and syncing busy/paused state from the latest beacon so stale writes are blocked;
            // track bounded backoff retries per `(deviceID, scope)` so follow-ups or same-gen beacons converge to the new hash.
            var trulyOfflineIDs = outcome.offlineIDs.filter { !staleDeviceIDs.contains($0) }
            var transientRetryBackoffMultiplier = 0
            for resetID in outcome.transientResetIDs where !staleDeviceIDs.contains(resetID) {
                let hasRecentBeacon: Bool = {
                    guard self.onlineByID[resetID] != nil,
                          let lastSeen = self.lastSeenAtByID[resetID] else { return false }
                    return currentNow.timeIntervalSince(lastSeen) <= self.beaconTTL
                }()
                let retryKey = "\(resetID):\(scopeKey.titleID):\(scopeKey.slot):\(scopeKey.localSavePath):\(scopeKey.cloudFilePath ?? "")"
                if hasRecentBeacon {
                    if let idx = finalRows.firstIndex(where: { $0.deviceID.lowercased() == resetID }) {
                        if let prev = previousRowsByID[resetID], prev.isOnline, !prev.authFailed {
                            finalRows[idx] = prev
                        }
                        if let onlineEntry = self.onlineByID[resetID] {
                            finalRows[idx].isOnline = true
                            finalRows[idx].host = onlineEntry.host
                            finalRows[idx].port = onlineEntry.tcpPort
                            finalRows[idx].isGameBusy = !onlineEntry.runningTitle.isEmpty
                            finalRows[idx].isPaused = onlineEntry.paused
                            finalRows[idx].runningTitle = onlineEntry.runningTitle
                        }
                        // R4-02: Clear freshness after transient failure (keeping isFromOfflineCache=false) so stale snapshots cannot masquerade as latest or writable.
                        finalRows[idx].isFreshQuery = false
                    }
                    let usedRetries = self.transientResetRetryCountByKey[retryKey] ?? 0
                    if usedRetries < self.maxTransientResetRetries {
                        let nextAttempt = usedRetries + 1
                        self.transientResetRetryCountByKey[retryKey] = nextAttempt
                        transientRetryBackoffMultiplier = max(transientRetryBackoffMultiplier, nextAttempt)
                    }
                } else {
                    self.transientResetRetryCountByKey.removeValue(forKey: retryKey)
                    trulyOfflineIDs.append(resetID)
                }
            }

            for idx in finalRows.indices {
                let lowerID = finalRows[idx].deviceID.lowercased()
                if let latestAuthMsg = self.authFailureMessageByID[lowerID] {
                    finalRows[idx].authFailed = true
                    finalRows[idx].authFailureReason = self.authFailureReasonByID[lowerID]
                    finalRows[idx].errorMessage = latestAuthMsg
                    finalRows[idx].isFreshQuery = false
                    finalRows[idx].isFromOfflineCache = true
                }
            }
            self.titleStatuses[upper] = finalRows
            // B07/B17: Clear stale conflict/failure warnings only when all paired devices are online, fresh, synced, and error-free.
            let expectedDeviceCount = self.devices.count
            let allFreshAndSynced = expectedDeviceCount > 0
                && finalRows.count >= expectedDeviceCount
                && finalRows.allSatisfy { row in
                    row.isOnline && row.isFreshQuery && !row.isFromOfflineCache
                        && !row.authFailed && (row.errorMessage ?? "").isEmpty
                        && row.consistency == .synced
                }
            if allFreshAndSynced,
               let prevMsg = self.lastSyncMessageByTitle[upper],
               !prevMsg.ok {
                self.lastSyncMessageByTitle.removeValue(forKey: upper)
            }

            let ts = currentNow
            for (lowerID, runningTitle, genVal, pausedFlag) in outcome.onlineUpdates where !staleDeviceIDs.contains(lowerID) {
                let retryKey = "\(lowerID):\(scopeKey.titleID):\(scopeKey.slot):\(scopeKey.localSavePath):\(scopeKey.cloudFilePath ?? "")"
                self.transientResetRetryCountByKey.removeValue(forKey: retryKey)
                self.lastSeenAtByID[lowerID] = ts
                let rowHost = finalRows.first(where: { $0.deviceID.lowercased() == lowerID })?.host ?? ""
                if var existing = self.onlineByID[lowerID] {
                    if !rowHost.isEmpty { existing.host = rowHost }
                    existing.runningTitle = runningTitle
                    existing.generation = max(existing.generation, genVal)
                    existing.paused = pausedFlag
                    existing.discoveredAt = ts
                    self.onlineByID[lowerID] = existing
                    self.observeRunningStateChange(for: existing)
                } else if let dev = self.devices.first(where: { $0.deviceID.lowercased() == lowerID }) {
                    let effectiveHost = rowHost.isEmpty ? (dev.lastHost ?? "") : rowHost
                    guard !effectiveHost.isEmpty else { continue }
                    let synthesized = DiscoveredSwitch(
                        deviceID: dev.deviceID,
                        deviceName: dev.deviceName,
                        model: dev.model,
                        host: effectiveHost,
                        tcpPort: dev.lastPort,
                        runningTitle: runningTitle,
                        generation: genVal,
                        paused: pausedFlag,
                        discoveredAt: ts
                    )
                    self.onlineByID[lowerID] = synthesized
                    self.observeRunningStateChange(for: synthesized)
                }
            }
            for offlineID in trulyOfflineIDs {
                self.markDeviceOffline(deviceID: offlineID)
            }

            if transientRetryBackoffMultiplier > 0, self.pendingFollowUpRefreshByTitle[upper] == nil {
                self.pendingFollowUpRefreshByTitle[upper] = PendingFollowUpRefresh(
                    localSave: localSave,
                    cloudFile: cloudFile,
                    slot: slot,
                    includeDevice: includeDevice,
                    cloudConfigInvalidReason: cloudConfigInvalidReason
                )
            }

            // R3-04 + R4-02: Once the current result lands, run a coalesced follow-up or transient retry
            // only if online non-fresh rows still exist and bounded backoff permits.
            if let followUp = self.pendingFollowUpRefreshByTitle.removeValue(forKey: upper),
               self.refreshGenerationByTitle[upper] == gen {
                let stillNeedsRefresh = finalRows.contains { row in
                    let lower = row.deviceID.lowercased()
                    guard self.authFailureMessageByID[lower] == nil, !row.authFailed else { return false }
                    if self.onlineByID[lower] != nil && (!row.isFreshQuery || row.isFromOfflineCache) {
                        return true
                    }
                    return false
                }
                if stillNeedsRefresh {
                    let backoffFactor = Double(max(1, transientRetryBackoffMultiplier))
                    let throttleNs = UInt64(max(0, self.beaconRefreshThrottleInterval * backoffFactor) * 1_000_000_000)
                    let expectedGen = gen
                    Task { @MainActor [weak self] in
                        if throttleNs > 0 {
                            try? await Task.sleep(nanoseconds: throttleNs)
                        }
                        guard let self,
                              !Task.isCancelled,
                              self.refreshGenerationByTitle[upper] == expectedGen else { return }
                        _ = self.refreshTitle(
                            upper,
                            localSave: followUp.localSave,
                            cloudFile: followUp.cloudFile,
                            slot: followUp.slot,
                            includeDevice: followUp.includeDevice,
                            cloudConfigInvalidReason: followUp.cloudConfigInvalidReason,
                            coalesceIfInFlight: true
                        )
                    }
                }
            }
        }
        inFlightReadRefreshByTitle[upper] = (scopeKey, gen, task)
        return task
    }
}
