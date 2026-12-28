import Foundation
import ShellUI
import SwitchSaveSync

/// R2-05: Thread-safe foreground auto-sync lifecycle token checked by background `Task.detached` `SyncCoordinator` writes before committing.
final class SwitchForegroundLifecycleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var inForeground: Bool = true
    private var busyWithGame: Bool = false
    private var autoSyncEnabled: Bool = true

    func update(generation: UInt64, inForeground: Bool, busyWithGame: Bool, autoSyncEnabled: Bool) {
        lock.lock()
        self.generation = generation
        self.inForeground = inForeground
        self.busyWithGame = busyWithGame
        self.autoSyncEnabled = autoSyncEnabled
        lock.unlock()
    }

    func shouldAbort(expectedGeneration: UInt64?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !inForeground || busyWithGame || !autoSyncEnabled { return true }
        if let expectedGeneration, generation != expectedGeneration { return true }
        return false
    }
}

/// Injectable iOS Switch LAN sync transport abstraction for unit testing without hardware.
public protocol ShellSwitchSyncTransport: Sendable {
    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch]
    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String
    func queryTitleResolvingUID(
        device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem)
    func queryTitlesResolvingUID(
        device: SwitchDeviceRecord, host: String, titleIDs: [String], includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse)
    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem)
    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone)
    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, purpose: String?, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone)
    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK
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
    ) throws -> SwitchTitleSyncOutcome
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
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?
    ) throws -> SwitchTitleSyncOutcome

    func requestPairing(
        host: String,
        port: UInt16,
        clientName: String,
        clientPlatform: String,
        requestID: String,
        clientPubkeyHex: String
    ) throws -> PairRequestResponse

    func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairStatusResponse

    func cancelPairing(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairCancelResponse
}

public extension ShellSwitchSyncTransport {
    func requestPairing(
        host: String,
        port: UInt16,
        clientName: String,
        clientPlatform: String,
        requestID: String,
        clientPubkeyHex: String
    ) throws -> PairRequestResponse {
        throw SwitchSyncError.protocolError("Pairing not supported by this transport.")
    }

    func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairStatusResponse {
        throw SwitchSyncError.protocolError("Pairing not supported by this transport.")
    }

    func cancelPairing(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairCancelResponse {
        PairCancelResponse(status: "cancelled")
    }
    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        device.preferredUserUID ?? ""
    }

    func queryTitleResolvingUID(
        device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem) {
        let uid = try resolveUserUID(device: device, host: host, registry: registry)
        var pinned = device
        if !uid.isEmpty { pinned.preferredUserUID = uid }
        let (response, item) = try queryTitle(device: pinned, host: host, titleID: titleID, includeDevice: includeDevice)
        return (uid, response, item)
    }

    func queryTitlesResolvingUID(
        device: SwitchDeviceRecord, host: String, titleIDs: [String], includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse) {
        var resolvedUID = device.preferredUserUID ?? ""
        var latestRunning = ""
        var latestGeneration: UInt64 = 0
        var latestPaused: Bool? = nil
        var items: [SaveStatusItem] = []
        var pinned = device
        for titleID in titleIDs {
            let res = try queryTitleResolvingUID(
                device: pinned,
                host: host,
                titleID: titleID,
                includeDevice: includeDevice,
                registry: registry
            )
            if !res.resolvedUID.isEmpty {
                resolvedUID = res.resolvedUID
                pinned.preferredUserUID = res.resolvedUID
            }
            if !res.response.runningTitle.isEmpty {
                latestRunning = res.response.runningTitle
            }
            latestGeneration = max(latestGeneration, res.response.generation)
            if let p = res.response.paused { latestPaused = p }
            items.append(res.item)
        }
        return (resolvedUID, QuerySavesResponse(runningTitle: latestRunning, generation: latestGeneration, paused: latestPaused, items: items))
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, purpose: String?, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        try pullTitle(device: device, host: host, titleID: titleID, includeDevice: includeDevice, to: destinationURL)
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
        backupHooks: SwitchSyncBackupHooks?,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)?
    ) throws -> SwitchTitleSyncOutcome {
        if shouldAbortBeforeWrite?() == true {
            throw SwitchSyncError.operationCancelled("Foreground sync invalidated before write.")
        }
        return try relaySyncWithCloud(
            device: device,
            host: host,
            titleID: titleID,
            registry: registry,
            cloudFolder: cloudFolder,
            slot: slot,
            includeDevice: includeDevice,
            resolution: resolution,
            expectedSnapshots: expectedSnapshots,
            authorization: authorization,
            directionPolicy: directionPolicy,
            backupHooks: backupHooks
        )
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
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        backupHooks: SwitchSyncBackupHooks? = nil
    ) throws -> SwitchTitleSyncOutcome {
        try relaySyncWithCloud(
            device: device,
            host: host,
            titleID: titleID,
            registry: registry,
            cloudFolder: cloudFolder,
            slot: slot,
            includeDevice: includeDevice,
            resolution: resolution,
            expectedSnapshots: expectedSnapshots,
            authorization: nil,
            directionPolicy: directionPolicy,
            backupHooks: backupHooks
        )
    }
}

public struct LiveShellSwitchSyncTransport: ShellSwitchSyncTransport {
    public init() {}

    public func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        let targets = LanDiscovery.buildProbeTargets(knownHosts: knownHosts, includeHotspotRange: true)
        return LanDiscovery.discover(
            udpPort: NXSyncConstants.defaultUDPPort,
            probeHosts: targets,
            sendBroadcastProbe: true,
            bindListenPort: false,
            timeout: timeout
        )
    }

    public func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            return try SwitchSyncCoordinator.resolvePinnedUserUID(
                explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: registry
            )
        }
    }

    public func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (QuerySavesResponse, SaveStatusItem) {
        let result = try queryTitleResolvingUID(device: device, host: host, titleID: titleID,
                                                includeDevice: includeDevice, registry: nil)
        return (result.response, result.item)
    }

    public func queryTitleResolvingUID(
        device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem) {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            return try SwitchSyncCoordinator.queryTitle(device: device, titleID: titleID, includeDevice: includeDevice,
                                                        client: client, registry: registry)
        }
    }

    public func queryTitlesResolvingUID(
        device: SwitchDeviceRecord, host: String, titleIDs: [String], includeDevice: Bool, registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse) {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            let uid = try SwitchSyncCoordinator.resolvePinnedUserUID(
                explicitUID: device.preferredUserUID ?? "",
                deviceID: device.deviceID,
                client: client,
                registry: registry
            )
            let response = try client.querySaves(titleIDs: titleIDs, userUID: uid, includeDevice: includeDevice)
            return (uid, response)
        }
    }

    public func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        try pullTitle(device: device, host: host, titleID: titleID, includeDevice: includeDevice, purpose: nil, to: destinationURL)
    }

    public func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, purpose: String?, to destinationURL: URL) throws -> (DMSyncArchiveResult, PullSaveDone) {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            let uid = try SwitchSyncCoordinator.resolvePinnedUserUID(explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: nil)
            return try client.pullSave(titleID: titleID, userUID: uid, includeDevice: includeDevice, purpose: purpose, to: destinationURL)
        }
    }

    public func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            let uid = try SwitchSyncCoordinator.resolvePinnedUserUID(explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: nil)
            return try client.pushSave(archiveURL: archiveURL, titleID: titleID, userUID: uid, expectedHash: expectedHash, includeDevice: includeDevice)
        }
    }

    public func relaySyncWithCloud(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        resolution: SwitchSyncConflictResolution?,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        authorization: SwitchManualWriteAuthorization? = nil,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        backupHooks: SwitchSyncBackupHooks? = nil
    ) throws -> SwitchTitleSyncOutcome {
        try relaySyncWithCloud(
            device: device,
            host: host,
            titleID: titleID,
            registry: registry,
            cloudFolder: cloudFolder,
            slot: slot,
            includeDevice: includeDevice,
            resolution: resolution,
            expectedSnapshots: expectedSnapshots,
            authorization: authorization,
            directionPolicy: directionPolicy,
            backupHooks: backupHooks,
            shouldAbortBeforeWrite: nil
        )
    }

    public func relaySyncWithCloud(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        resolution: SwitchSyncConflictResolution?,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        authorization: SwitchManualWriteAuthorization? = nil,
        directionPolicy: SwitchSyncDirectionPolicy = .bidirectional,
        backupHooks: SwitchSyncBackupHooks? = nil,
        shouldAbortBeforeWrite: (@Sendable () -> Bool)? = nil
    ) throws -> SwitchTitleSyncOutcome {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchSyncError.unauthorized("Missing link key.") }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(host: host, port: device.lastPort, linkKey: key, clientName: "iPhone", expectedDeviceID: device.deviceID)
            return try SwitchSyncCoordinator.syncTitle(
                deviceID: device.deviceID,
                titleID: titleID,
                client: client,
                registry: registry,
                cloudFolder: cloudFolder,
                slot: slot,
                userUID: device.preferredUserUID ?? "",
                includeDevice: includeDevice,
                resolution: resolution,
                expectedSnapshots: expectedSnapshots,
                authorization: authorization,
                directionPolicy: directionPolicy,
                backupHooks: backupHooks,
                shouldAbortBeforeWrite: shouldAbortBeforeWrite,
                allowSkippingRoutineWirelessBackup: true
            )
        }
    }

    public func requestPairing(
        host: String,
        port: UInt16,
        clientName: String,
        clientPlatform: String,
        requestID: String,
        clientPubkeyHex: String
    ) throws -> PairRequestResponse {
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        return try client.requestPairing(
            host: host,
            port: port,
            clientName: clientName,
            clientPlatform: clientPlatform,
            requestID: requestID,
            clientPubkeyHex: clientPubkeyHex
        )
    }

    public func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairStatusResponse {
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        return try client.pollPairingStatus(host: host, port: port, requestID: requestID)
    }

    public func cancelPairing(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairCancelResponse {
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        return try client.cancelPairing(host: host, port: port, requestID: requestID)
    }
}

extension ShellHostModel {
    private struct ObservedSwitchPatch: Sendable {
        let scope: SwitchSyncScope
        let switchHash: String?
        let cloudHash: String?
        let switchSaved: Date?
        let files: Int
        let bytes: UInt64
        let hasDeviceSave: Bool
        let hasSizeRecord: Bool
    }

    /// `Documents/` root. Local relay paths live under `Documents/switch-saves/<device_id>/<TitleID>/scopes/<scopeKey>/`, separate from iCloud single files.
    public var switchSyncRootDirectory: URL {
        config.appDataRoot.deletingLastPathComponent()
    }

    public func switchDeviceRegistry() throws -> SwitchDeviceRegistry {
        try SwitchDeviceRegistry(rootDirectory: switchSyncRootDirectory)
    }

    func reloadSwitchDevicesFromDisk() {
        guard let reg = try? switchDeviceRegistry() else {
            switchDeviceRecords = []
            switchDevices = []
            return
        }
        switchDeviceRecords = reg.allDevices()
        rebuildSwitchDeviceSummaries()
    }

    func rebuildSwitchDeviceSummaries() {
        let pairedIDs = Set(switchDeviceRecords.map { $0.deviceID.lowercased() })
        switchDevices = switchDeviceRecords.map { rec in
            let online = onlineSwitchByID[rec.deviceID.lowercased()]
            return SwitchDeviceSummary(
                deviceID: rec.deviceID,
                name: rec.displayName(discoveredName: online?.deviceName),
                model: online?.model ?? rec.model,
                host: online?.host ?? rec.lastHost,
                port: online?.tcpPort ?? rec.lastPort,
                isOnline: online != nil,
                isPaused: online?.paused ?? false,
                runningTitle: online?.runningTitle ?? "",
                linkKeyHex: rec.linkKeyHex
            )
        }
        // Deleted Switches (in tombstones) still broadcasting on LAN/hotspot must remain visible in nearby list so users can re-pair.
        nearbySwitches = onlineSwitchByID.values
            .filter { !pairedIDs.contains($0.deviceID.lowercased()) }
            .sorted { $0.deviceID < $1.deviceID }
            .map { found in
                SwitchNearbySummary(
                    deviceID: found.deviceID,
                    name: found.deviceName,
                    model: found.model,
                    host: found.host,
                    port: found.tcpPort
                )
            }
    }

    /// Triggers non-blocking fast discovery in the foreground (cached IPs + iOS Personal Hotspot `172.20.10.x`) and ensures the passive UDP listener is running.
    public func triggerSwitchDiscoveryIfNeeded() {
        guard switchIsInForeground, !isBusyWithGame else { return }
        startSwitchLiveMonitoringIfNeeded()
        if switchDiscoveryTask != nil { return }
        switchDiscoveryTask = Task { [weak self] in
            await self?.discoverSwitchesNow(timeout: 0.9)
            if !Task.isCancelled { self?.switchDiscoveryTask = nil }
        }
    }

    func syncSwitchLifecycleToken() {
        switchLifecycleBox.update(
            generation: switchForegroundAutoSyncGeneration,
            inForeground: switchIsInForeground,
            busyWithGame: isBusyWithGame,
            autoSyncEnabled: shellSettings.autoSyncSwitchOnForeground
        )
    }

    /// R3-01: Invalidates active foreground auto-sync generation and token immediately when the toggle is disabled or `UserDefaults` changes.
    public func setAutoSyncSwitchOnForeground(_ enabled: Bool) {
        if shellSettings.autoSyncSwitchOnForeground != enabled {
            shellSettings.storeAutoSyncSwitchOnForeground(enabled)
        }
        syncSwitchAutoSyncToggleFromSettings()
    }

    func syncSwitchAutoSyncToggleFromSettings() {
        if !shellSettings.autoSyncSwitchOnForeground {
            invalidateSwitchAutoSync()
        } else {
            syncSwitchLifecycleToken()
        }
    }

    public func handleDidEnterBackgroundForSwitchSync() {
        diagLog.record(
            component: "ios.lifecycle",
            event: "app_did_enter_background",
            trigger: "background_notification",
            fields: [
                "busyWithGame": String(isBusyWithGame),
                "lockCount": String(activeSavePathLocks.count),
                "pendingRetryTitles": String(pendingPostGameRetryTitles.count)
            ]
        )
        switchIsInForeground = false
        cancelPendingPlayWait(reason: "did_enter_background")
        for task in switchDeferredWakeRetryTaskByDevice.values { task.cancel() }
        switchDeferredWakeRetryTaskByDevice.removeAll()
        switchDeviceManifestRetry.reset()
        switchDiscoveryGeneration &+= 1
        switchDiscoveryTask?.cancel()
        switchDiscoveryTask = nil
        invalidateSwitchAutoSync()
        stopSwitchLiveMonitoring()
    }

    func invalidateSwitchAutoSync() {
        switchForegroundAutoSyncGeneration &+= 1
        syncSwitchLifecycleToken()
        switchForegroundAutoSyncTask?.cancel()
        switchForegroundAutoSyncTask = nil
        switchBeaconAutoSyncTask?.cancel()
        switchBeaconAutoSyncTask = nil
        switchPendingBeaconSyncTitles.removeAll()
        switchPendingBeaconFullSyncDevices.removeAll()
    }

    /// Called when the iOS/iPadOS app returns to the foreground (CODE-08 + R2-05):
    /// Uses `switchForegroundAutoSyncGeneration` and a thread-safe invalidation token so only the active owner clears task handles.
    @discardableResult
    public func handleWillEnterForegroundForSwitchSync() -> Task<Void, Never>? {
        switchIsInForeground = true
        switchDeviceManifestRetry.reset()
        syncSwitchLifecycleToken()
        diagLog.record(
            component: "ios.lifecycle",
            event: "app_will_enter_foreground",
            trigger: "foreground_notification",
            fields: [
                "busyWithGame": String(isBusyWithGame),
                "lockCount": String(activeSavePathLocks.count),
                "pendingRetryTitles": String(pendingPostGameRetryTitles.count),
                "autoSyncEnabled": String(shellSettings.autoSyncSwitchOnForeground)
            ]
        )
        guard !isBusyWithGame else { return nil }
        startSwitchLiveMonitoringIfNeeded()
        guard shellSettings.autoSyncSwitchOnForeground else {
            invalidateSwitchAutoSync()
            Task { [weak self] in
                await self?.syncSwitchDevicesNow(triggerDiscoveryOnImport: true)
                await MainActor.run { self?.triggerSwitchDiscoveryIfNeeded() }
            }
            return nil
        }
        if let running = switchForegroundAutoSyncTask { return running }
        if let running = switchBeaconAutoSyncTask { return running }
        switchForegroundAutoSyncGeneration &+= 1
        syncSwitchLifecycleToken()
        let gen = switchForegroundAutoSyncGeneration
        let debounce = max(0, config.switchForegroundSyncDebounce)
        let priorityRetry = pendingPostGameRetryTitles
        let task = Task { @MainActor [weak self] in
            if debounce > 0 {
                try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            }
            guard !Task.isCancelled,
                  let self,
                  self.switchIsInForeground,
                  self.switchForegroundAutoSyncGeneration == gen else {
                return
            }
            await self.performForegroundAutoSwitchRelayNow(
                expectedGeneration: gen,
                priorityTitleIDs: priorityRetry,
                trigger: "will_enter_foreground"
            )
            if self.switchForegroundAutoSyncGeneration == gen {
                self.switchForegroundAutoSyncTask = nil
            }
        }
        switchForegroundAutoSyncTask = task
        return task
    }

    /// B16: Runs a guarded single-title sync after exiting a game and verifying cloud publish.
    /// Coalesces with active foreground/beacon work, never blind-pushes conflicts, and queues `pendingPostGameRetryTitles` on failure/offline.
    @discardableResult
    func schedulePostGameReturnSwitchSync(titleID: String) -> Task<Void, Never>? {
        let upper = titleID.uppercased()
        guard case .enabled = resolveCloudConfigState(for: titleID) else {
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_skipped",
                trigger: "post_game_return",
                fields: ["titleID": upper, "reason": "cloud_disabled"]
            )
            return nil
        }
        guard shellSettings.autoSyncSwitchOnForeground else {
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_skipped",
                trigger: "post_game_return",
                fields: ["titleID": upper, "reason": "auto_sync_disabled"]
            )
            return nil
        }
        guard switchIsInForeground, !isBusyWithGame else {
            pendingPostGameRetryTitles.insert(upper)
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_deferred",
                trigger: "post_game_return",
                fields: ["titleID": upper, "reason": isBusyWithGame ? "busy_with_game" : "not_foreground"]
            )
            return nil
        }
        let now = config.now()
        if let lastAt = lastPostGameScheduleAtByTitle[upper], now.timeIntervalSince(lastAt) >= 0, now.timeIntervalSince(lastAt) < 1.5 {
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_deduped",
                trigger: "post_game_return",
                fields: ["titleID": upper, "reason": "recent_duplicate"]
            )
            return switchForegroundAutoSyncTask ?? switchBeaconAutoSyncTask
        }
        lastPostGameScheduleAtByTitle[upper] = now
        pendingPostGameRetryTitles.insert(upper)
        for dev in switchDeviceRecords {
            pendingPostGameRetryByDevice[dev.deviceID.lowercased(), default: []].insert(upper)
        }

        // If foreground or beacon sync is running, keep it alive and coalesce this title into the pending queue.
        if let running = switchForegroundAutoSyncTask {
            for dev in switchDeviceRecords {
                switchPendingBeaconSyncTitles[dev.deviceID.lowercased(), default: []].insert(upper)
            }
            scheduleBeaconAutoSwitchRelay()
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_merged",
                trigger: "post_game_return",
                fields: ["titleID": upper, "target": "foreground_in_flight"]
            )
            return running
        }
        if let running = switchBeaconAutoSyncTask {
            for dev in switchDeviceRecords {
                switchPendingBeaconSyncTitles[dev.deviceID.lowercased(), default: []].insert(upper)
            }
            diagLog.record(
                component: "ios.autosync",
                event: "post_game_sync_merged",
                trigger: "post_game_return",
                fields: ["titleID": upper, "target": "beacon_in_flight"]
            )
            return running
        }

        switchForegroundAutoSyncGeneration &+= 1
        syncSwitchLifecycleToken()
        let gen = switchForegroundAutoSyncGeneration
        diagLog.record(
            component: "ios.autosync",
            event: "post_game_sync_scheduled",
            trigger: "post_game_return",
            fields: ["titleID": upper, "lockCount": String(activeSavePathLocks.count)]
        )
        let task = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.switchIsInForeground,
                  self.switchForegroundAutoSyncGeneration == gen else {
                return
            }
            await self.performForegroundAutoSwitchRelayNow(
                expectedGeneration: gen,
                onlyTitleIDs: [upper],
                priorityTitleIDs: [upper],
                skipDiscovery: false,
                onlyDeviceID: nil,
                trigger: "post_game_return"
            )
            if self.switchForegroundAutoSyncGeneration == gen {
                self.switchForegroundAutoSyncTask = nil
            }
        }
        switchForegroundAutoSyncTask = task
        return task
    }

    /// One drain per foreground session. A new event while a transfer is in flight
    /// joins the next batch instead of cancelling an already authorized write.
    private func scheduleBeaconAutoSwitchRelay() {
        let hasPending = !switchPendingBeaconSyncTitles.isEmpty || !switchPendingBeaconFullSyncDevices.isEmpty
        guard switchBeaconAutoSyncTask == nil, switchIsInForeground, !isBusyWithGame,
              shellSettings.autoSyncSwitchOnForeground, hasPending else { return }
        let generation = switchForegroundAutoSyncGeneration
        let debounce = max(0, config.switchBeaconSyncDebounce)
        switchBeaconAutoSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(debounce))
            guard !Task.isCancelled, let self else { return }
            defer {
                if self.switchForegroundAutoSyncGeneration == generation { self.switchBeaconAutoSyncTask = nil }
            }
            await self.switchForegroundAutoSyncTask?.value
            while !Task.isCancelled, self.switchForegroundAutoSyncGeneration == generation,
                  self.switchIsInForeground, !self.isBusyWithGame, self.shellSettings.autoSyncSwitchOnForeground {
                let candidateDevices = self.switchPendingBeaconFullSyncDevices
                    .union(self.switchPendingBeaconSyncTitles.keys)
                    .sorted()
                guard let device = candidateDevices.first(where: { id in
                    guard let online = self.onlineSwitchByID[id] else { return false }
                    return !online.paused && online.activeTitle == nil && self.switchAuthFailureByDevice[id] == nil
                }) else { break }
                let runFull = self.switchPendingBeaconFullSyncDevices.remove(device) != nil
                let titles = self.switchPendingBeaconSyncTitles.removeValue(forKey: device) ?? []
                if !runFull && titles.isEmpty { continue }
                await self.performForegroundAutoSwitchRelayNow(
                    expectedGeneration: generation,
                    onlyTitleIDs: runFull ? nil : titles,
                    priorityTitleIDs: titles,
                    skipDiscovery: true,
                    onlyDeviceID: device,
                    trigger: runFull ? "beacon_wake" : "beacon_game_exit"
                )
            }
        }
    }

    public func performForegroundAutoSwitchRelayNow(
        expectedGeneration: UInt64? = nil,
        onlyTitleIDs: Set<String>? = nil,
        priorityTitleIDs: Set<String> = [],
        skipDiscovery: Bool = false,
        onlyDeviceID: String? = nil,
        trigger: String = "manual_or_foreground"
    ) async {
        let expectedGeneration = expectedGeneration ?? switchForegroundAutoSyncGeneration
        let sweepOpID = "ios-sync-\(UUID().uuidString.prefix(8))"
        let sweepStart = config.now()
        syncSwitchLifecycleToken()
        func isStillAuthorized() -> Bool {
            guard !Task.isCancelled,
                  switchIsInForeground,
                  !isBusyWithGame,
                  shellSettings.autoSyncSwitchOnForeground else {
                return false
            }
            if switchForegroundAutoSyncGeneration != expectedGeneration {
                return false
            }
            return true
        }

        guard isStillAuthorized() else {
            diagLog.record(
                component: "ios.autosync",
                event: "auto_sync_skipped",
                opID: sweepOpID,
                trigger: trigger,
                fields: ["reason": "not_authorized"]
            )
            return
        }
        if !skipDiscovery {
            await syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
            guard isStillAuthorized(), !switchDeviceRecords.isEmpty else {
                diagLog.record(
                    component: "ios.autosync",
                    event: "auto_sync_skipped",
                    opID: sweepOpID,
                    trigger: trigger,
                    fields: ["reason": switchDeviceRecords.isEmpty ? "no_paired_devices" : "not_authorized_after_manifest"]
                )
                return
            }
            await discoverSwitchesNow(timeout: 0.9)
            guard isStillAuthorized() else { return }
        }

        diagLog.record(
            component: "ios.autosync",
            event: "auto_sync_batch_started",
            opID: sweepOpID,
            trigger: trigger,
            fields: [
                "scope": onlyTitleIDs.map { $0.sorted().joined(separator: ",") } ?? "all",
                "onlineDevices": String(onlineSwitchByID.count)
            ]
        )

        let pairedSnapshot = switchDeviceRecords
        let entriesSnapshot = entries
        let rootDir = switchSyncRootDirectory
        let transport = config.switchSyncTransport
        let nowProvider = config.now
        let lifecycleBox = switchLifecycleBox
        let abortToken: @Sendable () -> Bool = {
            lifecycleBox.shouldAbort(expectedGeneration: expectedGeneration)
        }

        var needsBackupScan = false
        defer { if needsBackupScan && isStillAuthorized() { startBackupScan() } }
        for rec in pairedSnapshot {
            guard isStillAuthorized() else { return }
            let lowerID = rec.deviceID.lowercased()
            if let onlyDeviceID, lowerID != onlyDeviceID { continue }
            guard switchAuthFailureByDevice[lowerID] == nil, let online = onlineSwitchByID[lowerID],
                  !online.paused, online.activeTitle == nil else {
                diagLog.record(
                    component: "ios.autosync",
                    event: "auto_sync_device_skipped",
                    opID: sweepOpID,
                    trigger: trigger,
                    fields: [
                        "deviceID": lowerID,
                        "reason": switchAuthFailureByDevice[lowerID] != nil ? "auth_failed" : (onlineSwitchByID[lowerID] == nil ? "offline" : "busy_or_paused")
                    ]
                )
                continue
            }
            // B03 (iOS): Record sweep timestamp and endpoint, clearing the previous circuit-breaker flag.
            if onlyTitleIDs == nil {
                let sweepNow = config.now()
                let ep = "\(online.host):\(online.tcpPort)"
                switchLastWakeSweepAtByDevice[lowerID] = sweepNow
                switchLastWakeSweepGenByDevice[lowerID] = online.generation
                switchLastWakeSweepEndpointByDevice[lowerID] = ep
                switchLastWakeSweepAttemptByEndpoint["\(lowerID)|\(ep)"] = sweepNow
            }
            switchWakeSweepAbortReasonByDevice.removeValue(forKey: lowerID)

            // An exit or generation bump observed during foreground discovery is superseded by this full sweep.
            let exits = onlyTitleIDs == nil ? switchPendingBeaconSyncTitles.removeValue(forKey: lowerID) : nil
            if onlyTitleIDs == nil { switchPendingBeaconFullSyncDevices.remove(lowerID) }
            let targets = onlyTitleIDs ?? exits
            let recent = switchLastPlayedByID[lowerID]
            var candidates: [(index: Int, folder: URL, file: URL, priority: Bool)] = []
            for (index, entry) in entriesSnapshot.enumerated() {
                let upper = entry.id.uppercased()
                if let targets, !targets.contains(upper) { continue }
                guard case .enabled(let folder) = resolveCloudConfigState(for: entry.id) else { continue }
                let file = SwitchDeviceRegistry.cloudArchiveURL(in: folder, titleID: upper, slot: effectivePlayerSlot(for: entry.id))
                candidates.append((index, folder, file, upper == recent || priorityTitleIDs.contains(upper)))
            }
            let orderedEntryIndices = await Task.detached(priority: .utility) { [candidates] in
                var scopedFolders: [URL] = []
                var seenPaths: Set<String> = []
                for candidate in candidates where seenPaths.insert(candidate.folder.standardizedFileURL.path).inserted {
                    if candidate.folder.startAccessingSecurityScopedResource() {
                        scopedFolders.append(candidate.folder)
                    }
                }
                defer {
                    for folder in scopedFolders {
                        folder.stopAccessingSecurityScopedResource()
                    }
                }
                return candidates.map { candidate in
                    let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.file.path)
                    let size = (attrs?[.size] as? NSNumber)?.uint64Value
                    return (candidate.priority ? 0 : size == nil ? 2 : 1, size ?? 0, candidate.index)
                }.sorted(by: <).map { $0.2 }
            }.value
            for entryIndex in orderedEntryIndices {
                let entry = entriesSnapshot[entryIndex]
                guard isStillAuthorized() else { return }
                if let abortReason = switchWakeSweepAbortReasonByDevice.removeValue(forKey: lowerID) {
                    // B03 (iOS): On circuit break, keep pending titles and schedule a bounded retry after cooldown.
                    switchDeferredWakeSweepNeededByDevice.insert(lowerID)
                    scheduleDeferredSwitchWakeRetry(deviceID: lowerID, after: switchWakeSweepCooldownSeconds)
                    diagLog.record(
                        level: "warning",
                        component: "ios.wake",
                        event: "wake_sweep_circuit_broken",
                        opID: sweepOpID,
                        trigger: abortReason,
                        durationMs: Int((config.now().timeIntervalSince(sweepStart) * 1000).rounded()),
                        fields: ["deviceID": lowerID]
                    )
                    break
                }
                if switchAuthFailureByDevice[lowerID] != nil { break }
                guard let latestOnline = onlineSwitchByID[lowerID],
                      !latestOnline.paused,
                      latestOnline.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    break
                }
                let host = latestOnline.host.isEmpty ? (rec.lastHost ?? "") : latestOnline.host
                guard !host.isEmpty, var currentDevice = switchDeviceRecords.first(where: { $0.deviceID.lowercased() == lowerID }),
                      currentDevice.linkKeyHex == rec.linkKeyHex,
                      case .enabled(let cloudFolder) = resolveCloudConfigState(for: entry.id) else { continue }
                currentDevice.lastPort = latestOnline.tcpPort

                let upper = entry.id.uppercased()
                let deviceTitleKey = "\(lowerID):\(upper)"
                if trigger == "beacon_wake",
                   let recentPost = lastPostGameSyncAtByDeviceTitle[deviceTitleKey],
                   config.now().timeIntervalSince(recentPost) >= 0,
                   config.now().timeIntervalSince(recentPost) < 5.0 {
                    // B16: Skip only titles synced for the same device within 5s after game exit; never drop other devices or reconnect syncs.
                    diagLog.record(
                        component: "ios.autosync",
                        event: "auto_sync_skipped_recent_post_game",
                        opID: sweepOpID,
                        trigger: trigger,
                        fields: ["deviceID": lowerID, "titleID": upper]
                    )
                    continue
                }
                let folder = appFolder(for: entry.id)
                let slot = effectivePlayerSlot(for: entry.id)
                let saveURL = CloudSaveSyncCheck.saveURL(in: folder, slot: slot)
                guard !SaveArchiveService.hasPendingPullJournal(in: folder, slot: slot) else { continue }
                guard let pathLock = acquireSavePathLock(for: saveURL) else { continue }
                let opKey = "\(lowerID):\(upper)"
                guard switchBusyKeys.insert(opKey).inserted else {
                    releaseSavePathLock(pathLock)
                    continue
                }
                switchRefreshGenerationByGame[upper] = (switchRefreshGenerationByGame[upper] ?? 0) &+ 1
                let includeDevice = (slot == 1)
                // CODE-13: Always use and create the slot's standard `<save>-backups/` directory instead of passing nil.
                let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: folder, slot: slot)
                var opDurationMs = 0
                var result: Result<SwitchTitleSyncOutcome, Error> = .failure(SwitchSyncError.operationCancelled("Not started."))
                var didAbortDuringRetry = false
                let maxInlineAttempts = 1 + switchAutoSyncTransientRetryDelays.count
                for attempt in 0..<maxInlineAttempts {
                    if attempt > 0 {
                        guard isStillAuthorized(),
                              switchAuthFailureByDevice[lowerID] == nil,
                              let retryOnline = onlineSwitchByID[lowerID],
                              !retryOnline.paused,
                              retryOnline.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              retryOnline.host == latestOnline.host,
                              retryOnline.tcpPort == latestOnline.tcpPort else {
                            didAbortDuringRetry = true
                            break
                        }
                        let delay = max(0.01, switchAutoSyncTransientRetryDelays[attempt - 1])
                        diagLog.record(
                            level: "warning",
                            component: "ios.autosync",
                            event: "auto_sync_transient_retry",
                            opID: sweepOpID,
                            trigger: trigger,
                            fields: [
                                "deviceID": lowerID,
                                "titleID": upper,
                                "attempt": String(attempt),
                                "delayMs": String(Int((delay * 1000).rounded()))
                            ]
                        )
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard isStillAuthorized(),
                              switchAuthFailureByDevice[lowerID] == nil,
                              let afterSleepOnline = onlineSwitchByID[lowerID],
                              !afterSleepOnline.paused,
                              afterSleepOnline.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                              afterSleepOnline.host == latestOnline.host,
                              afterSleepOnline.tcpPort == latestOnline.tcpPort else {
                            didAbortDuringRetry = true
                            break
                        }
                    }

                    let attemptDate = nowProvider()
                    let opStart = config.now()
                    let attemptResult: Result<SwitchTitleSyncOutcome, Error> = await Task.detached(priority: .utility) { [currentDevice] in
                        let scoped = cloudFolder.startAccessingSecurityScopedResource()
                        defer { if scoped { cloudFolder.stopAccessingSecurityScopedResource() } }
                        do {
                            let reg = try self.registryForSaveOperations(at: rootDir)
                            let outcome = try transport.relaySyncWithCloud(
                                device: currentDevice,
                                host: host,
                                titleID: upper,
                                registry: reg,
                                cloudFolder: cloudFolder,
                                slot: slot,
                                includeDevice: includeDevice,
                                resolution: nil,
                                expectedSnapshots: nil,
                                authorization: nil,
                                directionPolicy: .bidirectional,
                                backupHooks: SwitchSyncBackupHooks(
                                    backupsRoot: backupsRoot,
                                    requireExplicitBackupsRoot: true,
                                    deviceID: rec.deviceID,
                                    deviceName: rec.deviceName,
                                    playerSlot: slot,
                                    now: { attemptDate }
                                ),
                                shouldAbortBeforeWrite: abortToken
                            )
                            return .success(outcome)
                        } catch {
                            return .failure(error)
                        }
                    }.value
                    opDurationMs = Int((config.now().timeIntervalSince(opStart) * 1000).rounded())
                    result = attemptResult

                    if case .failure(let err) = attemptResult,
                       attempt < switchAutoSyncTransientRetryDelays.count,
                       Self.isRetryableIOSTransportError(err) {
                        continue
                    }
                    break
                }

                switchBusyKeys.remove(opKey)
                releaseSavePathLock(pathLock)

                if didAbortDuringRetry {
                    switchPendingBeaconSyncTitles[lowerID, default: []].insert(upper)
                    switchPendingTransientRecoveryTitles[lowerID, default: []].insert(upper)
                    switchLastTransientRecoveryAttemptAt[deviceTitleKey] = config.now()
                    if !isStillAuthorized() { return }
                    continue
                }

                // R2-05: Recheck foreground generation after releasing the lock so stale tasks never pollute new UI errors or refreshes.
                guard isStillAuthorized() else { return }

                guard let latest = onlineSwitchByID[lowerID] else { break }
                if latest.host != latestOnline.host || latest.tcpPort != latestOnline.tcpPort {
                    switchPendingBeaconSyncTitles[lowerID, default: []].insert(upper)
                    scheduleBeaconAutoSwitchRelay()
                    break
                }
                switch result {
                case .success(let outcome):
                    switchLastSeenByID[lowerID] = config.now()
                    switchLastErrorByDevice.removeValue(forKey: lowerID)
                    if case .pushedFromCloudToSwitch(_, let generation, _) = outcome {
                        if generation >= latest.generation { onlineSwitchByID[lowerID]?.generation = generation }
                        if latest.generation == generation {
                            switchPendingBeaconSyncTitles[lowerID]?.remove(upper)
                            if switchPendingBeaconSyncTitles[lowerID]?.isEmpty == true {
                                switchPendingBeaconSyncTitles.removeValue(forKey: lowerID)
                            }
                        }
                    }
                    let completeForDevice: () -> Void = {
                        self.pendingPostGameRetryByDevice[lowerID]?.remove(upper)
                        if self.pendingPostGameRetryByDevice[lowerID]?.isEmpty == true {
                            self.pendingPostGameRetryByDevice.removeValue(forKey: lowerID)
                        }
                        if !self.pendingPostGameRetryByDevice.values.contains(where: { $0.contains(upper) }) {
                            self.pendingPostGameRetryTitles.remove(upper)
                        }
                        self.switchPendingBeaconSyncTitles[lowerID]?.remove(upper)
                        if self.switchPendingBeaconSyncTitles[lowerID]?.isEmpty == true {
                            self.switchPendingBeaconSyncTitles.removeValue(forKey: lowerID)
                        }
                        self.switchPendingTransientRecoveryTitles[lowerID]?.remove(upper)
                        if self.switchPendingTransientRecoveryTitles[lowerID]?.isEmpty == true {
                            self.switchPendingTransientRecoveryTitles.removeValue(forKey: lowerID)
                        }
                        self.switchTransientRecoveryCountByDeviceTitle.removeValue(forKey: deviceTitleKey)
                        self.switchLastTransientRecoveryAttemptAt.removeValue(forKey: deviceTitleKey)
                        self.lastPostGameSyncAtByDeviceTitle[deviceTitleKey] = self.config.now()
                    }
                    switch outcome {
                    case .pulledFromSwitchToCloud(_, let files):
                        completeForDevice()
                        switchConflictTitles.remove(upper)
                        switchDeferredWakeRetryCountByDevice.removeValue(forKey: lowerID)
                        needsBackupScan = true
                        recordCloudSyncNote(for: entry.id, text: hostText("Last sync: pulled from Switch"))
                        invalidateCloudArchiveMetadata(for: entry.id)
                        diagLog.record(component: "ios.autosync", event: "auto_sync_pulled", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper, "direction": "switch_to_cloud", "files": String(files)])
                    case .pushedFromCloudToSwitch:
                        completeForDevice()
                        switchConflictTitles.remove(upper)
                        switchDeferredWakeRetryCountByDevice.removeValue(forKey: lowerID)
                        needsBackupScan = true
                        recordCloudSyncNote(for: entry.id, text: hostText("Last sync: pushed to Switch"))
                        diagLog.record(component: "ios.autosync", event: "auto_sync_pushed", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper, "direction": "cloud_to_switch"])
                    case .conflict:
                        completeForDevice()
                        switchConflictTitles.insert(upper)
                        recordCloudSyncNote(for: entry.id, text: hostText("Last sync: conflict waiting for choice"))
                        diagLog.record(level: "warning", component: "ios.autosync", event: "auto_sync_conflict", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                    case .alreadyInStep:
                        completeForDevice()
                        switchConflictTitles.remove(upper)
                        switchDeferredWakeRetryCountByDevice.removeValue(forKey: lowerID)
                        recordCloudSyncNote(for: entry.id, text: hostText("Last sync: in step"))
                        diagLog.record(component: "ios.autosync", event: "auto_sync_in_step", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                        continue
                    case .skippedBusy:
                        diagLog.record(component: "ios.autosync", event: "auto_sync_skipped_busy", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                        continue
                    case .skippedLocalNewer, .skippedRemoteNewer:
                        diagLog.record(component: "ios.autosync", event: "auto_sync_skipped_direction", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                        continue
                    case .skippedRemoteMissingContainer:
                        completeForDevice()
                        diagLog.record(component: "ios.autosync", event: "auto_sync_skipped_missing_container", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                        continue
                    }
                    if switchRowsByGame[upper] != nil { await refreshSwitchSavesNow(for: entry.id) }
                case .failure(let err):
                    if case SwitchSyncError.operationCancelled = err {
                        diagLog.record(component: "ios.autosync", event: "auto_sync_cancelled", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper])
                        return
                    }
                    if case SwitchSyncError.connectionFailed = err {
                        switchWakeSweepAbortReasonByDevice[lowerID] = "connection_failed"
                    }
                    let formatted = Self.formatSwitchError(err)
                    switchLastErrorByDevice[lowerID] = formatted
                    recordCloudSyncNote(for: entry.id, text: hostText("Last sync failed"))
                    diagLog.record(level: "error", component: "ios.autosync", event: "auto_sync_failed", opID: sweepOpID, trigger: trigger, durationMs: opDurationMs, fields: ["deviceID": lowerID, "titleID": upper, "error": String(describing: err)])
                    if let syncErr = err as? SwitchSyncError, syncErr.isAuthFailure {
                        recordIOSSwitchAuthFailure(deviceID: lowerID, message: formatted)
                        details = entries.map(detail(for:))
                    } else if Self.isRetryableIOSTransportError(err) {
                        // r12: After bounded retries exhaust, keep pending intent so later same-gen online/heartbeat beacons recover after cooldown.
                        switchPendingBeaconSyncTitles[lowerID, default: []].insert(upper)
                        switchPendingTransientRecoveryTitles[lowerID, default: []].insert(upper)
                        switchLastTransientRecoveryAttemptAt[deviceTitleKey] = config.now()
                        diagLog.record(
                            level: "warning",
                            component: "ios.autosync",
                            event: "auto_sync_transient_deferred",
                            opID: sweepOpID,
                            trigger: trigger,
                            fields: ["deviceID": lowerID, "titleID": upper, "error": String(describing: err)]
                        )
                        markSwitchDeviceOffline(deviceID: lowerID)
                        details = entries.map(detail(for:))
                    } else if Self.isOfflineSwitchError(err) {
                        markSwitchDeviceOffline(deviceID: lowerID)
                        details = entries.map(detail(for:))
                    } else if switchRowsByGame[upper] != nil {
                        await refreshSwitchSavesNow(for: entry.id)
                    }
                }
            }
        }
    }

    /// Rebuilds the passive UDP listener when returning from background (iOS reclaims suspended UDP sockets).
    public func restartSwitchLiveMonitoringIfNeeded() {
        guard !isBusyWithGame else { return }
        stopSwitchLiveMonitoring()
        startSwitchLiveMonitoringIfNeeded()
    }

    public func startSwitchLiveMonitoringIfNeeded() {
        guard switchIsInForeground else { return }
        if switchBeaconListener == nil || switchBeaconListener?.running == false {
            switchBeaconListener?.stop()
            let listener = LanBeaconListener { [weak self] beacon in
                Task { @MainActor [weak self] in
                    self?.handleIncomingSwitchBeacon(beacon, at: beacon.discoveredAt)
                }
            }
            if listener.start() {
                switchBeaconListener = listener
            } else {
                switchBeaconListener = nil
            }
        }
        if switchPresenceTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateSwitchPresenceTimeouts()
                }
            }
            timer.tolerance = 0.5
            switchPresenceTimer = timer
        }
    }

    public func stopSwitchLiveMonitoring() {
        switchBeaconListener?.stop()
        switchBeaconListener = nil
        switchPresenceTimer?.invalidate()
        switchPresenceTimer = nil
    }

    public func handleIncomingSwitchBeacon(_ item: DiscoveredSwitch, at timestamp: Date? = nil) {
        guard switchIsInForeground else { return }
        let lower = item.deviceID.lowercased()
        let ts = timestamp ?? config.now()
        if let seen = switchLastSeenByID[lower], ts < seen { return }
        let previousOnline = onlineSwitchByID[lower]
        switchLastSeenByID[lower] = ts
        guard !item.hasSameState(as: previousOnline) else {
            maybeRecoverPendingSyncOnBeacon(for: item, at: ts)
            return
        }
        let existingRecord = switchDeviceRecords.first { $0.deviceID.lowercased() == lower }
        let persistedGeneration = existingRecord?.lastGeneration
        let currentRunning = item.activeTitle ?? ""
        var stamped = item
        stamped.discoveredAt = ts
        onlineSwitchByID[lower] = stamped

        if let existing = existingRecord,
           existing.lastHost != item.host || existing.lastPort != item.tcpPort || existing.lastGeneration != item.generation {
            do {
                let reg = try switchDeviceRegistry()
                try reg.updateFromDiscovery(stamped)
                switchDeviceRecords = reg.allDevices()
            } catch {
                switchLastErrorByDevice[lower] = Self.formatSwitchError(error)
            }
        }

        let summaryChanged: Bool = {
            guard let prev = previousOnline else { return true }
            return prev.host != item.host
                || prev.tcpPort != item.tcpPort
                || prev.paused != item.paused
                || prev.runningTitle != item.runningTitle
                || prev.model != item.model
                || prev.deviceName != item.deviceName
        }()

        var anyRowChanged = false
        for tid in Array(switchRowsByGame.keys) {
            guard var rows = switchRowsByGame[tid] else { continue }
            var changed = false
            let authErr = switchAuthFailureByDevice[lower]
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lower {
                let busy = !currentRunning.isEmpty
                if !rows[idx].isOnline || rows[idx].isBusy != busy || rows[idx].isPaused != item.paused || rows[idx].runningTitle != item.runningTitle || (authErr != nil && !rows[idx].authFailed) {
                    rows[idx].isOnline = true
                    rows[idx].isBusy = busy
                    rows[idx].isPaused = item.paused
                    rows[idx].runningTitle = item.runningTitle
                    if let authErr {
                        rows[idx].authFailed = true
                        rows[idx].errorMessage = authErr
                        rows[idx].isFreshQuery = false
                        rows[idx].isFromOfflineCache = true
                    }
                    // CODE-09: Beacons prove reachability only and never flip offline cache rows to writable fresh state.
                    changed = true
                }
            }
            if changed {
                switchRowsByGame[tid] = rows
                anyRowChanged = true
            }
        }

        // Rebuild UI summary and details only when visible device state or rows actually change.
        if summaryChanged || anyRowChanged {
            rebuildSwitchDeviceSummaries()
            details = entries.map(detail(for:))
        }

        // Foreground monitor: debounces safe bidirectional sync on game-exit transitions or generation bumps for idle, unpaused, authenticated Switches.
        // B03 (iOS): Real game exits run immediately; brief sleep wakes and same-endpoint flaps observe the 45s cooldown; new endpoints proceed immediately.
        guard existingRecord != nil, switchAuthFailureByDevice[lower] == nil else { return }
        if let playing = item.activeTitle { switchLastPlayedByID[lower] = playing }
        let endpoint = "\(item.host):\(item.tcpPort)"
        let prevEndpoint = switchLastWakeSweepEndpointByDevice[lower]
        let endpointChanged = (prevEndpoint != nil && prevEndpoint != endpoint)
        let lastAtForEndpoint = switchLastWakeSweepAttemptByEndpoint["\(lower)|\(endpoint)"]
        let endpointRecentlySwept: Bool = {
            guard let lastAtForEndpoint else { return false }
            let dt = ts.timeIntervalSince(lastAtForEndpoint)
            return dt >= 0 && dt < switchWakeSweepCooldownSeconds
        }()
        if endpointChanged && !endpointRecentlySwept {
            switchLastWakeSweepAtByDevice.removeValue(forKey: lower)
            switchLastWakeSweepGenByDevice.removeValue(forKey: lower)
            switchWakeSweepAbortReasonByDevice.removeValue(forKey: lower)
        }
        diagLog.record(
            component: "ios.presence",
            event: endpointChanged ? "beacon_endpoint_changed" : (previousOnline == nil ? "beacon_online" : "beacon_state_changed"),
            trigger: "udp_beacon",
            fields: [
                "deviceID": lower,
                "gen": String(item.generation),
                "prevGen": previousOnline.map { String($0.generation) } ?? "none",
                "paused": String(item.paused),
                "hasActiveTitle": String(item.activeTitle != nil),
                "endpointChanged": String(endpointChanged)
            ]
        )
        guard shellSettings.autoSyncSwitchOnForeground else { return }
        if previousOnline == nil {
            // B-5: Never let a prior 5s post-game dedup suppress an offline reconnect sync.
            lastPostGameSyncAtByDeviceTitle = lastPostGameSyncAtByDeviceTitle.filter { !$0.key.hasPrefix(lower + ":") }
        }
        if let exited = previousOnline?.activeTitle, exited != item.activeTitle {
            lastPostGameSyncAtByDeviceTitle.removeValue(forKey: "\(lower):\(exited.uppercased())")
            switchPendingBeaconSyncTitles[lower, default: []].insert(exited)
            switchPendingTransientRecoveryTitles[lower]?.remove(exited)
            switchTransientRecoveryCountByDeviceTitle.removeValue(forKey: "\(lower):\(exited)")
            switchLastTransientRecoveryAttemptAt.removeValue(forKey: "\(lower):\(exited)")
        } else if item.hasUnobservedGenerationBump(after: previousOnline, persistedGeneration: persistedGeneration) || endpointChanged {
            // B-5: Clear recent post-game dedup on generation bumps or endpoint changes so new saves always sync.
            lastPostGameSyncAtByDeviceTitle = lastPostGameSyncAtByDeviceTitle.filter { !$0.key.hasPrefix(lower + ":") }
            let withinCooldown: Bool = {
                if endpointChanged && !endpointRecentlySwept { return false }
                guard let lastAt = switchLastWakeSweepAtByDevice[lower] else { return false }
                let elapsed = ts.timeIntervalSince(lastAt)
                return elapsed >= 0 && elapsed < switchWakeSweepCooldownSeconds
            }()
            if withinCooldown {
                let isGenBump = item.hasUnobservedGenerationBump(after: previousOnline, persistedGeneration: persistedGeneration)
                if isGenBump {
                    switchDeferredWakeSweepNeededByDevice.insert(lower)
                    let elapsed = switchLastWakeSweepAtByDevice[lower].map { max(0, ts.timeIntervalSince($0)) } ?? 0
                    let remain = max(0.05, switchWakeSweepCooldownSeconds - elapsed)
                    scheduleDeferredSwitchWakeRetry(deviceID: lower, after: remain)
                }
                diagLog.record(
                    component: "ios.wake",
                    event: "wake_sweep_skipped_cooldown",
                    trigger: endpointChanged ? "endpoint_flap" : (previousOnline == nil ? "beacon_online" : "generation_bump"),
                    fields: ["deviceID": lower, "gen": String(item.generation), "deferredRetry": String(isGenBump)]
                )
            } else {
                switchDeferredWakeSweepNeededByDevice.remove(lower)
                switchLastWakeSweepAtByDevice[lower] = ts
                switchLastWakeSweepGenByDevice[lower] = item.generation
                switchLastWakeSweepEndpointByDevice[lower] = endpoint
                switchLastWakeSweepAttemptByEndpoint["\(lower)|\(endpoint)"] = ts
                switchPendingBeaconFullSyncDevices.insert(lower)
            }
        }
        if currentRunning.isEmpty && !item.paused {
            if canDispatchPendingBeaconSync(for: lower, at: ts) {
                scheduleBeaconAutoSwitchRelay()
            }
        }
    }

    public func evaluateSwitchPresenceTimeouts(at currentDate: Date? = nil, ttl: TimeInterval = 11.0) {
        let current = currentDate ?? config.now()
        let expired = onlineSwitchByID.compactMap { lowerID, item -> String? in
            guard !switchBusyKeys.contains(where: { $0.hasPrefix(lowerID + ":") }) else { return nil }
            let seen = switchLastSeenByID[lowerID] ?? item.discoveredAt
            return current.timeIntervalSince(seen) > ttl ? lowerID : nil
        }
        guard !expired.isEmpty else { return }
        for lowerID in expired {
            markSwitchDeviceOffline(deviceID: lowerID)
        }
        rebuildSwitchDeviceSummaries()
        details = entries.map(detail(for:))
    }

    func markSwitchDeviceOffline(deviceID: String) {
        let lower = deviceID.lowercased()
        if let running = onlineSwitchByID.removeValue(forKey: lower)?.activeTitle,
           shellSettings.autoSyncSwitchOnForeground {
            switchPendingBeaconSyncTitles[lower, default: []].insert(running)
        }
        switchLastSeenByID.removeValue(forKey: lower)
        for tid in Array(switchRowsByGame.keys) {
            guard var rows = switchRowsByGame[tid] else { continue }
            var changed = false
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lower {
                if rows[idx].isOnline || rows[idx].isBusy || rows[idx].isPaused || !rows[idx].isFromOfflineCache || rows[idx].isFreshQuery {
                    rows[idx].isOnline = false
                    rows[idx].isBusy = false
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
            if changed { switchRowsByGame[tid] = rows }
        }
    }

    func recordIOSSwitchAuthFailure(deviceID lowerID: String, message: String) {
        switchAuthGenerationByDevice[lowerID] = (switchAuthGenerationByDevice[lowerID] ?? 0) &+ 1
        switchAuthFailureByDevice[lowerID] = message
        for tid in Array(switchRowsByGame.keys) {
            guard var rows = switchRowsByGame[tid] else { continue }
            var changed = false
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lowerID {
                rows[idx].authFailed = true
                rows[idx].errorMessage = message
                rows[idx].isFreshQuery = false
                rows[idx].isFromOfflineCache = true
                changed = true
            }
            if changed { switchRowsByGame[tid] = rows }
        }
    }

    /// CR-18: Merge active scan results per `discoveredAt` so older replies never overwrite newer passive beacons; TTL handles offline transitions.
    public func discoverSwitchesNow(timeout: TimeInterval = 1.5) async {
        guard switchIsInForeground else { return }
        switchDiscoveryGeneration &+= 1
        let generation = switchDiscoveryGeneration
        let knownHosts = switchDeviceRecords.compactMap(\.lastHost)
        let transport = config.switchSyncTransport
        let found = await Task.detached(priority: .utility) {
            transport.discover(knownHosts: knownHosts, timeout: timeout)
        }.value
        guard !Task.isCancelled, switchIsInForeground, switchDiscoveryGeneration == generation else { return }
        for item in found { handleIncomingSwitchBeacon(item, at: item.discoveredAt) }
    }

    public func saveSwitchDeviceNow(
        deviceID: String,
        name: String,
        host: String,
        linkKeyHex: String,
        model: String = "Switch",
        port: UInt16 = NXSyncConstants.defaultTCPPort
    ) async -> String? {
        let cleanID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanKey = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanID.count == 16, DMSyncArchive.isLowerHexString(cleanID), LinkKey(hex: cleanKey) != nil else {
            return hostText("Enter a valid 16-character device ID and 64-character link key.")
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let reg = try switchDeviceRegistry()
            let existing = reg.device(id: cleanID)
            let resolvedPort = port != 0 ? port : (existing?.lastPort ?? NXSyncConstants.defaultTCPPort)
            let record = SwitchDeviceRecord(
                deviceID: cleanID,
                deviceName: cleanName.isEmpty ? (existing?.deviceName ?? "Nintendo Switch") : cleanName,
                model: cleanModel.isEmpty ? (existing?.model ?? "Switch") : cleanModel,
                linkKeyHex: cleanKey,
                lastHost: cleanHost.isEmpty ? existing?.lastHost : cleanHost,
                lastPort: resolvedPort,
                lastSeen: existing?.lastSeen,
                lastGeneration: existing?.lastGeneration ?? 0,
                preferredUserUID: existing?.preferredUserUID,
                preferredUserName: existing?.preferredUserName
            )
            try reg.upsertDevice(record)
            if existing?.linkKeyHex != cleanKey {
                invalidateSwitchAutoSync()
                switchAuthGenerationByDevice[cleanID, default: 0] &+= 1
                switchAuthFailureByDevice.removeValue(forKey: cleanID)
                switchLastErrorByDevice.removeValue(forKey: cleanID)
            }
            switchDeviceRecords = reg.allDevices()
            rebuildSwitchDeviceSummaries()
            details = entries.map(detail(for:))
            await syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
            return nil
        } catch {
            return hostText("Could not save Switch device settings.")
        }
    }

    public func removeSwitchDeviceNow(deviceID: String) async {
        let lower = deviceID.lowercased()
        do {
            let reg = try switchDeviceRegistry()
            try reg.removeDevice(id: deviceID, purgeRelayData: false)
            switchDeviceRecords = reg.allDevices()
        } catch {
            switchLastErrorByDevice[lower] = Self.formatSwitchError(error)
            return
        }
        invalidateSwitchAutoSync()
        clearSwitchRuntimeState(lower)
        rebuildSwitchDeviceSummaries()
        details = entries.map(detail(for:))
        await syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
    }

    public func renameSwitchDeviceNow(deviceID: String, newName: String) async -> String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return hostText("Device name must not be empty.")
        }
        do {
            let reg = try switchDeviceRegistry()
            _ = try reg.renameDevice(id: deviceID, to: trimmed, now: config.now())
            switchDeviceRecords = reg.allDevices()
            rebuildSwitchDeviceSummaries()
            details = entries.map(detail(for:))
            await syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
            return nil
        } catch {
            return hostText("Could not rename Switch device.")
        }
    }

    // MARK: - WarpPoint v2 encrypted mutual pairing confirmation (iOS, X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF, no plaintext fallback)

    private func currentPairingEndpoint(for target: SwitchNearbySummary) -> (host: String, port: UInt16) {
        if let live = onlineSwitchByID[target.deviceID.lowercased()], !live.host.isEmpty {
            return (live.host, live.tcpPort)
        }
        return (target.host, target.port)
    }

    public func startSwitchPairingNow(
        target: SwitchNearbySummary,
        requestID: String = SwitchSyncClient.generatePairingRequestID()
    ) async -> SwitchPairingStartResult {
        let transport = config.switchSyncTransport
        let clientName = ProcessInfo.processInfo.hostName.isEmpty ? "iPhone" : ProcessInfo.processInfo.hostName
        let handshake = PairingClientHandshake(clientName: clientName, clientPlatform: "iOS", requestID: requestID)
        let endpoint = currentPairingEndpoint(for: target)
        let expectedID = target.deviceID
        let res: Result<(resp: PairRequestResponse, session: PairingSessionState?), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let resp = try transport.requestPairing(
                    host: endpoint.host,
                    port: endpoint.port,
                    clientName: handshake.clientName,
                    clientPlatform: handshake.clientPlatform,
                    requestID: handshake.requestID,
                    clientPubkeyHex: handshake.clientPublicKeyHex
                )
                if resp.status == "busy" { return .success((resp, nil)) }
                let session = try handshake.finalize(with: resp, expectedDeviceID: expectedID)
                return .success((resp, session))
            } catch {
                return .failure(error)
            }
        }.value
        switch res {
        case .failure(let err):
            return .failed(Self.formatSwitchError(err))
        case .success(let pair):
            if pair.resp.status == "busy" { return .busy }
            guard let session = pair.session, session.pinCode.count == 6 else {
                return .failed(hostText("Could not start pairing with this Switch."))
            }
            activePairingSessions[session.requestID] = session
            let ttl = min(max(pair.resp.expiresInSec ?? 90, 5), 95)
            return .pending(requestID: session.requestID, pinCode: session.pinCode, expiresInSec: ttl)
        }
    }

    public func pollSwitchPairingNow(target: SwitchNearbySummary, requestID: String) async -> SwitchPairingPollResult {
        let transport = config.switchSyncTransport
        let endpoint = currentPairingEndpoint(for: target)
        let res: Result<PairStatusResponse, Error> = await Task.detached(priority: .userInitiated) {
            Result {
                try transport.pollPairingStatus(host: endpoint.host, port: endpoint.port, requestID: requestID)
            }
        }.value
        switch res {
        case .failure(let err):
            return .failed(Self.formatSwitchError(err))
        case .success(let status):
            switch status.status {
            case "pending": return .pending
            case "rejected":
                activePairingSessions.removeValue(forKey: requestID.lowercased())
                return .rejected
            case "expired":
                activePairingSessions.removeValue(forKey: requestID.lowercased())
                return .expired
            case "busy":
                activePairingSessions.removeValue(forKey: requestID.lowercased())
                return .busy
            case "approved":
                guard let session = activePairingSessions.removeValue(forKey: requestID.lowercased()) else {
                    return .expired
                }
                let creds: VerifiedPairingCredentials
                do {
                    creds = try PairingCrypto.decryptApprovedCredentials(response: status, session: session)
                } catch {
                    return .failed(Self.formatSwitchError(error))
                }
                // H-3: Verify decrypted device_id matches target host and persist model and tcp_port.
                guard creds.deviceID.caseInsensitiveCompare(target.deviceID) == .orderedSame else {
                    return .failed(hostText("The Switch at this address has a different device ID."))
                }
                let devName = creds.deviceName.isEmpty ? target.name : creds.deviceName
                let devModel = creds.model.isEmpty ? target.model : creds.model
                let devPort = creds.tcpPort != 0 ? creds.tcpPort : endpoint.port
                let saveErr = await saveSwitchDeviceNow(
                    deviceID: creds.deviceID,
                    name: devName,
                    host: endpoint.host,
                    linkKeyHex: creds.linkKeyHex,
                    model: devModel,
                    port: devPort
                )
                if let saveErr {
                    return .failed(saveErr)
                }
                notice = hostText("Paired with \(devName).")
                return .approved(deviceName: devName)
            default:
                return .pending
            }
        }
    }

    public func cancelSwitchPairingNow(target: SwitchNearbySummary, requestID: String) async {
        activePairingSessions.removeValue(forKey: requestID.lowercased())
        let endpoint = currentPairingEndpoint(for: target)
        let transport = config.switchSyncTransport
        _ = await Task.detached(priority: .utility) {
            try? transport.cancelPairing(host: endpoint.host, port: endpoint.port, requestID: requestID)
        }.value
    }

    func clearSwitchRuntimeState(_ lower: String) {
        onlineSwitchByID.removeValue(forKey: lower)
        switchLastSeenByID.removeValue(forKey: lower)
        switchLastPlayedByID.removeValue(forKey: lower)
        switchPendingBeaconSyncTitles.removeValue(forKey: lower)
        switchPendingBeaconFullSyncDevices.remove(lower)
        switchAuthFailureByDevice.removeValue(forKey: lower)
        switchLastErrorByDevice.removeValue(forKey: lower)
        switchAuthGenerationByDevice.removeValue(forKey: lower)
        for tid in Array(switchRowsByGame.keys) {
            switchRowsByGame[tid]?.removeAll { $0.deviceID.lowercased() == lower }
        }
    }

    func switchRows(for id: String) -> [SwitchGameRowState] {
        let upper = id.uppercased()
        if let existing = switchRowsByGame[upper] {
            return existing
        }
        let cloudFolder = resolvedCloudFolderURL(for: id)
        let hasCloud = cloudFolder != nil
        let slot = effectivePlayerSlot(for: id)
        let includeDevice = (slot == 1)
        let cloudFile = cloudFolder.map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: upper, slot: slot) }
        let reg = try? switchDeviceRegistry()
        return switchDeviceRecords.map { rec in
            let online = onlineSwitchByID[rec.deviceID.lowercased()]
            let scope = SwitchSyncScope(
                deviceID: rec.deviceID,
                titleID: upper,
                userUID: rec.preferredUserUID ?? "",
                slot: slot,
                includeDevice: includeDevice,
                cloudFileURL: cloudFile
            )
            let meta = reg?.loadRelayMetadata(scope: scope)
            return makeSwitchRow(
                record: rec,
                online: online,
                isBusy: !(online?.runningTitle.isEmpty ?? true),
                isPaused: online?.paused ?? false,
                runningTitle: online?.runningTitle ?? "",
                switchHash: meta?.lastSwitchHash,
                cloudHash: meta?.lastCloudHash,
                switchSaved: meta?.switchSaved,
                switchBytes: meta?.bytes ?? 0,
                switchFiles: meta?.files ?? 0,
                compareHash: meta?.lastCloudHash,
                baseHash: meta?.lastSyncedHash ?? meta?.lastLocalSyncedHash,
                hasCloudRelay: hasCloud
            )
        }
    }

    /// CR-10 + CR-17 + CR-19 + CODE-02 + CODE-09:
    /// Uses `DMSyncArchive.inspectCloudArchive` (removing `inspectHeader` and `cloud ?? local` fallbacks),
    /// distinguishes `stale` from `off`, and guards with per-device `switchAuthGenerationByDevice`.
    public func refreshSwitchSavesNow(for id: String) async {
        let upper = id.uppercased()
        let gen = (switchRefreshGenerationByGame[upper] ?? 0) &+ 1
        switchRefreshGenerationByGame[upper] = gen
        let records = switchDeviceRecords
        let onlineMap = onlineSwitchByID
        let startAuthGens = switchAuthGenerationByDevice
        let existingAuthErrors = switchAuthFailureByDevice
        let rootDir = switchSyncRootDirectory
        let folder = appFolder(for: id)
        let slot = effectivePlayerSlot(for: id)
        let saveURL = CloudSaveSyncCheck.saveURL(in: folder, slot: slot)
        let includeDevice = (slot == 1)
        let cloudConfig = resolveCloudConfigState(for: id)
        let cloudFolder: URL? = {
            if case .enabled(let url) = cloudConfig { return url }
            return nil
        }()
        let cloudConfigInvalid = (cloudConfig == .configInvalid)
        let hasCloud = (cloudFolder != nil)
        let cloudFile = cloudFolder.map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: upper, slot: slot) }
        let transport = config.switchSyncTransport
        let locale = activeHostLocale

        let outcome: (
            rows: [SwitchGameRowState],
            offlineIDs: [String],
            onlineUpdates: [(lowerID: String, host: String, runningTitle: String, generation: UInt64, paused: Bool)],
            clearedAuthIDs: [String],
            failedAuthByID: [String: String],
            patches: [ObservedSwitchPatch],
            pinnedUIDUpdated: Bool
        ) = await Task.detached(priority: .userInitiated) {
            let scoped = cloudFolder?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { cloudFolder?.stopAccessingSecurityScopedResource() } }
            let reg = try? self.registryForSaveOperations(at: rootDir)
            let localHash = CloudSaveSyncCheck.localSave(save: saveURL, includeDevice: includeDevice)?.hash

            // CODE-02: Unified cloud inspection distinguishing stale/disabled/corrupt/unreadable/absent/valid with no fallback hashes.
            let cloudInspection: DMSyncCloudInspection? = {
                guard let cloudFolder, let cloudFile else { return nil }
                return DMSyncArchive.inspectCloudArchive(
                    in: cloudFolder,
                    cloudFile: cloudFile,
                    expectedTitleID: upper,
                    downloadTimeout: 0.0
                )
            }()
            var cloudRawHash: String?
            var cloudCanonicalHash: String?
            var cloudCorrupt = false
            var cloudCorruptRawSHA256: String?
            var cloudReadError: String?
            if let cloudInspection {
                switch cloudInspection {
                case .absent:
                    break
                case .placeholder(let reason), .unreadable(let reason):
                    cloudReadError = reason
                case .corrupt(let ver):
                    cloudCorrupt = true
                    cloudCorruptRawSHA256 = ver.rawFileSHA256
                case .valid(let result, _):
                    cloudRawHash = result.snapshot.hash
                    cloudCanonicalHash = result.canonicalNativeHash ?? result.snapshot.hash
                }
            }
            let backupsRootStr = CloudSaveSyncCheck.backupsRoot(in: folder, slot: slot).standardizedFileURL.path
            let localSaveStr = saveURL.standardizedFileURL.path
            let cloudFileStr = cloudFile?.standardizedFileURL.path

            let compareHash: String? = hasCloud ? cloudCanonicalHash : localHash
            var offlineIDs: [String] = []
            var onlineUpdates: [(lowerID: String, host: String, runningTitle: String, generation: UInt64, paused: Bool)] = []
            var clearedAuthIDs: [String] = []
            var failedAuthByID: [String: String] = [:]
            var patches: [ObservedSwitchPatch] = []
            var pinnedUIDUpdated = false

            let rows: [SwitchGameRowState] = records.map { originalRec in
                let lowerID = originalRec.deviceID.lowercased()
                var rec = originalRec
                let online = onlineMap[lowerID]
                if let online { rec.lastPort = online.tcpPort }
                let host = online?.host ?? rec.lastHost

                if let host, !host.isEmpty {
                    do {
                        let (resolvedUID, resp, item) = try transport.queryTitleResolvingUID(
                            device: rec, host: host, titleID: upper, includeDevice: includeDevice, registry: reg
                        )
                        if !resolvedUID.isEmpty && rec.preferredUserUID?.lowercased() != resolvedUID.lowercased() {
                            rec.preferredUserUID = resolvedUID
                            if let reg {
                                try reg.updatePreferredUserUID(resolvedUID, forDeviceID: rec.deviceID)
                            }
                            pinnedUIDUpdated = true
                        }
                        let scope = SwitchSyncScope(
                            deviceID: rec.deviceID,
                            titleID: upper,
                            userUID: rec.preferredUserUID ?? "",
                            slot: slot,
                            includeDevice: includeDevice,
                            cloudFileURL: cloudFile
                        )
                        let cached = reg?.loadRelayMetadata(scope: scope)
                        // CODE-02: Separate relay baseline from direct baseline.
                        let baseHash = hasCloud ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash

                        clearedAuthIDs.append(lowerID)
                        let isBusy = item.busy || !resp.runningTitle.isEmpty
                        let hasQueryError = !item.error.isEmpty
                        let isPaused = resp.paused ?? online?.paused ?? false
                        onlineUpdates.append((lowerID, host, resp.runningTitle, resp.generation, isPaused))

                        if isBusy || hasQueryError {
                            return Self.buildRowState(
                                record: rec,
                                online: online,
                                isOnline: true,
                                isBusy: isBusy,
                                isPaused: isPaused,
                                runningTitle: resp.runningTitle,
                                switchHash: cached?.lastSwitchHash,
                                cloudHash: cloudRawHash,
                                switchSaved: cached?.switchSaved,
                                switchBytes: cached?.bytes ?? 0,
                                switchFiles: cached?.files ?? 0,
                                compareHash: compareHash,
                                baseHash: baseHash,
                                hasCloudRelay: hasCloud,
                                cloudConfigInvalid: cloudConfigInvalid,
                                cloudCorrupt: cloudCorrupt,
                                isFromOfflineCache: false,
                                isFreshQuery: !hasQueryError,
                                authFailed: false,
                                errorMessage: hasQueryError ? item.error : cloudReadError,
                                resolvedUID: rec.preferredUserUID,
                                slot: slot,
                                includeDevice: includeDevice,
                                localSavePath: localSaveStr,
                                localHash: localHash,
                                cloudFilePath: cloudFileStr,
                                cloudCorruptRawSHA256: cloudCorruptRawSHA256,
                                backupsRootPath: backupsRootStr,
                                locale: locale
                            )
                        }

                        let sHash = item.hash.isEmpty ? nil : item.hash
                        let savedDate: Date? = {
                            if item.saved > 0 {
                                return Date(timeIntervalSince1970: TimeInterval(item.saved))
                            }
                            if let sHash, sHash == cached?.lastSwitchHash {
                                return cached?.switchSaved
                            }
                            return nil
                        }()
                        patches.append(ObservedSwitchPatch(
                            scope: scope,
                            switchHash: sHash,
                            cloudHash: cloudRawHash,
                            switchSaved: savedDate,
                            files: Int(item.files),
                            bytes: item.size,
                            hasDeviceSave: item.hasDeviceSave,
                            hasSizeRecord: item.hasSizeRecord
                        ))

                        return Self.buildRowState(
                            record: rec,
                            online: online,
                            isOnline: true,
                            isBusy: false,
                            isPaused: isPaused,
                            runningTitle: resp.runningTitle,
                            switchHash: sHash,
                            cloudHash: cloudRawHash,
                            switchSaved: savedDate,
                            switchBytes: item.size,
                            switchFiles: Int(item.files),
                            compareHash: compareHash,
                            baseHash: baseHash,
                            hasCloudRelay: hasCloud,
                            cloudConfigInvalid: cloudConfigInvalid,
                            cloudCorrupt: cloudCorrupt,
                            isFromOfflineCache: false,
                            isFreshQuery: true,
                            authFailed: false,
                            errorMessage: cloudReadError,
                            resolvedUID: rec.preferredUserUID,
                            slot: slot,
                            includeDevice: includeDevice,
                            localSavePath: localSaveStr,
                            localHash: localHash,
                            cloudFilePath: cloudFileStr,
                            cloudCorruptRawSHA256: cloudCorruptRawSHA256,
                            backupsRootPath: backupsRootStr,
                            locale: locale
                        )
                    } catch {
                        let scope = SwitchSyncScope(
                            deviceID: rec.deviceID,
                            titleID: upper,
                            userUID: rec.preferredUserUID ?? "",
                            slot: slot,
                            includeDevice: includeDevice,
                            cloudFileURL: cloudFile
                        )
                        let cached = reg?.loadRelayMetadata(scope: scope)
                        let baseHash = hasCloud ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash
                        if Self.isOfflineSwitchError(error) {
                            offlineIDs.append(lowerID)
                            return Self.buildRowState(
                                record: rec,
                                online: nil,
                                isOnline: false,
                                isBusy: false,
                                isPaused: false,
                                runningTitle: "",
                                switchHash: cached?.lastSwitchHash,
                                cloudHash: cloudRawHash,
                                switchSaved: cached?.switchSaved,
                                switchBytes: cached?.bytes ?? 0,
                                switchFiles: cached?.files ?? 0,
                                compareHash: compareHash,
                                baseHash: baseHash,
                                hasCloudRelay: hasCloud,
                                cloudConfigInvalid: cloudConfigInvalid,
                                cloudCorrupt: cloudCorrupt,
                                isFromOfflineCache: true,
                                isFreshQuery: false,
                                authFailed: existingAuthErrors[lowerID] != nil,
                                errorMessage: existingAuthErrors[lowerID],
                                locale: locale
                            )
                        }
                        if let syncErr = error as? SwitchSyncError, syncErr.isAuthFailure {
                            let formatted = Self.formatSwitchError(error)
                            failedAuthByID[lowerID] = formatted
                            return Self.buildRowState(
                                record: rec,
                                online: online,
                                isOnline: true,
                                isBusy: false,
                                isPaused: false,
                                runningTitle: "",
                                switchHash: cached?.lastSwitchHash,
                                cloudHash: cloudRawHash,
                                switchSaved: cached?.switchSaved,
                                switchBytes: cached?.bytes ?? 0,
                                switchFiles: cached?.files ?? 0,
                                compareHash: compareHash,
                                baseHash: baseHash,
                                hasCloudRelay: hasCloud,
                                cloudConfigInvalid: cloudConfigInvalid,
                                cloudCorrupt: cloudCorrupt,
                                isFromOfflineCache: true,
                                isFreshQuery: false,
                                authFailed: true,
                                errorMessage: formatted,
                                locale: locale
                            )
                        }
                        let isPausedErr: Bool
                        if case SwitchSyncError.paused = error { isPausedErr = true } else { isPausedErr = online?.paused ?? false }
                        onlineUpdates.append((lowerID, host, online?.runningTitle ?? "", online?.generation ?? rec.lastGeneration, isPausedErr))
                        return Self.buildRowState(
                            record: rec,
                            online: online,
                            isOnline: true,
                            isBusy: !(online?.runningTitle.isEmpty ?? true),
                            isPaused: isPausedErr,
                            runningTitle: online?.runningTitle ?? "",
                            switchHash: cached?.lastSwitchHash,
                            cloudHash: cloudRawHash,
                            switchSaved: cached?.switchSaved,
                            switchBytes: cached?.bytes ?? 0,
                            switchFiles: cached?.files ?? 0,
                            compareHash: compareHash,
                            baseHash: baseHash,
                            hasCloudRelay: hasCloud,
                            cloudConfigInvalid: cloudConfigInvalid,
                            cloudCorrupt: cloudCorrupt,
                            isFromOfflineCache: false,
                            isFreshQuery: false,
                            authFailed: false,
                            errorMessage: Self.formatSwitchError(error),
                            locale: locale
                        )
                    }
                }

                offlineIDs.append(lowerID)
                let scope = SwitchSyncScope(
                    deviceID: rec.deviceID,
                    titleID: upper,
                    userUID: rec.preferredUserUID ?? "",
                    slot: slot,
                    includeDevice: includeDevice,
                    cloudFileURL: cloudFile
                )
                let cached = reg?.loadRelayMetadata(scope: scope)
                let baseHash = hasCloud ? cached?.lastSyncedHash : cached?.lastLocalSyncedHash
                return Self.buildRowState(
                    record: rec,
                    online: nil,
                    isOnline: false,
                    isBusy: false,
                    isPaused: false,
                    runningTitle: "",
                    switchHash: cached?.lastSwitchHash,
                    cloudHash: cloudRawHash,
                    switchSaved: cached?.switchSaved,
                    switchBytes: cached?.bytes ?? 0,
                    switchFiles: cached?.files ?? 0,
                    compareHash: compareHash,
                    baseHash: baseHash,
                    hasCloudRelay: hasCloud,
                    cloudConfigInvalid: cloudConfigInvalid,
                    cloudCorrupt: cloudCorrupt,
                    isFromOfflineCache: true,
                    isFreshQuery: false,
                    authFailed: existingAuthErrors[lowerID] != nil,
                    errorMessage: existingAuthErrors[lowerID],
                    locale: locale
                )
            }
            return (rows, offlineIDs, onlineUpdates, clearedAuthIDs, failedAuthByID, patches, pinnedUIDUpdated)
        }.value

        guard switchRefreshGenerationByGame[upper] == gen else { return }
        let currentRecordMap = Dictionary(
            uniqueKeysWithValues: switchDeviceRecords.map { ($0.deviceID.lowercased(), $0) }
        )
        let staleDeviceIDs: Set<String> = Set(records.compactMap { previous in
            let key = previous.deviceID.lowercased()
            let endpointUnchanged = DiscoveredSwitch.stillCurrent(onlineMap[key], current: onlineSwitchByID[key])
            let credentialsUnchanged = currentRecordMap[key]?.linkKeyHex == previous.linkKeyHex
            return (endpointUnchanged && credentialsUnchanged) ? nil : key
        })
        if !records.isEmpty && staleDeviceIDs.count == records.count {
            return
        }
        if let reg = try? switchDeviceRegistry() {
            for patch in outcome.patches where !staleDeviceIDs.contains(patch.scope.deviceID.lowercased()) {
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
                switchDeviceRecords = reg.allDevices()
            }
        }

        // CODE-09: Per-device auth generation guard.
        for (lowerID, authMsg) in outcome.failedAuthByID where !staleDeviceIDs.contains(lowerID) {
            recordIOSSwitchAuthFailure(deviceID: lowerID, message: authMsg)
        }
        for clearedID in outcome.clearedAuthIDs where !staleDeviceIDs.contains(clearedID) {
            let startedGen = startAuthGens[clearedID] ?? 0
            let currentGen = switchAuthGenerationByDevice[clearedID] ?? 0
            if startedGen == currentGen {
                switchAuthFailureByDevice.removeValue(forKey: clearedID)
            }
        }

        let previousRowsByID = Dictionary(
            uniqueKeysWithValues: (switchRowsByGame[upper] ?? []).map { ($0.deviceID.lowercased(), $0) }
        )
        var finalRows: [SwitchGameRowState] = []
        finalRows.reserveCapacity(outcome.rows.count)
        for row in outcome.rows {
            let lowerID = row.deviceID.lowercased()
            if staleDeviceIDs.contains(lowerID) {
                if currentRecordMap[lowerID] != nil, let existing = previousRowsByID[lowerID] {
                    finalRows.append(existing)
                }
            } else {
                finalRows.append(row)
            }
        }
        for idx in finalRows.indices {
            let lowerID = finalRows[idx].deviceID.lowercased()
            if let latestAuth = switchAuthFailureByDevice[lowerID] {
                finalRows[idx].authFailed = true
                finalRows[idx].errorMessage = latestAuth
                finalRows[idx].isFreshQuery = false
                finalRows[idx].isFromOfflineCache = true
            }
        }

        let ts = config.now()
        for upd in outcome.onlineUpdates where !staleDeviceIDs.contains(upd.lowerID) {
            switchLastSeenByID[upd.lowerID] = ts
            if var existing = onlineSwitchByID[upd.lowerID] {
                existing.host = upd.host
                existing.runningTitle = upd.runningTitle
                existing.generation = upd.generation
                existing.paused = upd.paused
                existing.discoveredAt = ts
                onlineSwitchByID[upd.lowerID] = existing
            } else if let rec = switchDeviceRecords.first(where: { $0.deviceID.lowercased() == upd.lowerID }) {
                onlineSwitchByID[upd.lowerID] = DiscoveredSwitch(
                    deviceID: rec.deviceID,
                    deviceName: rec.deviceName,
                    model: rec.model,
                    host: upd.host,
                    tcpPort: rec.lastPort,
                    runningTitle: upd.runningTitle,
                    generation: upd.generation,
                    paused: upd.paused,
                    discoveredAt: ts
                )
            }
        }
        for offlineID in outcome.offlineIDs where !staleDeviceIDs.contains(offlineID) {
            markSwitchDeviceOffline(deviceID: offlineID)
        }
        switchRowsByGame[upper] = finalRows
        rebuildSwitchDeviceSummaries()
        refresh(id)
    }

    /// R2-02: Executes the immutable request frozen before presenting the iOS confirmation sheet (device, UID, slot, path, versions, corrupt SHA-256).
    /// Never re-reads rows or disk after confirmation to backfill authorization.
    public func executeSwitchManualActionNow(for id: String, request: SwitchManualActionRequest) async -> SwitchSyncActionOutcome {
        switch request.kind {
        case .directPullFromSwitch:
            return await pullSwitchToLocalNow(for: id, deviceID: request.deviceID, frozenRequest: request)
        case .directPushToSwitch:
            return await pushLocalToSwitchNow(for: id, deviceID: request.deviceID, frozenRequest: request)
        case .relaySwitchToCloud:
            let expected = SwitchSyncExpectedSnapshots(cloudHash: request.expectedCloudHash, switchHash: request.expectedSwitchHash)
            return await relaySyncSwitchWithCloudNow(
                for: id,
                deviceID: request.deviceID,
                preferSwitch: true,
                expectedSnapshots: expected,
                frozenRequest: request
            )
        case .relayCloudToSwitch:
            let expected = SwitchSyncExpectedSnapshots(cloudHash: request.expectedCloudHash, switchHash: request.expectedSwitchHash)
            return await relaySyncSwitchWithCloudNow(
                for: id,
                deviceID: request.deviceID,
                preferSwitch: false,
                expectedSnapshots: expected,
                frozenRequest: request
            )
        }
    }

    private enum IOSSwitchWriteValidation {
        case valid(record: SwitchDeviceRecord, host: String)
        case invalid(String)
    }

    /// R2-02: Verifies live online, auth, pause, running state, and frozen context before iOS direct or relay writes.
    private func validateIOSSwitchWriteDevice(
        deviceID: String,
        upperTitleID: String,
        slot: Int,
        includeDevice: Bool,
        saveURL: URL,
        cloudFile: URL?,
        frozenRequest: SwitchManualActionRequest?
    ) -> IOSSwitchWriteValidation {
        let lowerID = deviceID.lowercased()
        if let authErr = switchAuthFailureByDevice[lowerID] {
            return .invalid(authErr)
        }
        guard let rec = switchDeviceRecords.first(where: { $0.deviceID.lowercased() == lowerID }) else {
            return .invalid(hostText("Switch IP address or link key is missing."))
        }
        // R2-02: Require live online, unpaused, and idle state; never fall back to lastHost while offline.
        guard let online = onlineSwitchByID[lowerID] else {
            return .invalid(hostText("Save state changed after confirmation. Refresh and try again."))
        }
        if online.paused {
            return .invalid(hostText("Sync is paused on Switch."))
        }
        if !online.runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .invalid(hostText("Close the running game on Switch first."))
        }
        let host = online.host.isEmpty ? (rec.lastHost ?? "") : online.host
        guard !host.isEmpty else {
            return .invalid(hostText("Switch IP address or link key is missing."))
        }
        if let frozen = frozenRequest {
            guard frozen.deviceID.lowercased() == lowerID,
                  frozen.slot == slot,
                  frozen.includeDevice == includeDevice else {
                return .invalid(hostText("Save state changed after confirmation. Refresh and try again."))
            }
            if let expLocalPath = frozen.localSavePath,
               saveURL.standardizedFileURL.path != URL(fileURLWithPath: expLocalPath).standardizedFileURL.path {
                return .invalid(hostText("Save state changed after confirmation. Refresh and try again."))
            }
            if let expCloudPath = frozen.cloudFilePath,
               cloudFile?.standardizedFileURL.path != URL(fileURLWithPath: expCloudPath).standardizedFileURL.path {
                return .invalid(hostText("Save state changed after confirmation. Refresh and try again."))
            }
            if let expUID = frozen.resolvedUID, !expUID.isEmpty,
               let currentUID = rec.preferredUserUID?.lowercased(), !currentUID.isEmpty,
               expUID != currentUID {
                return .invalid(hostText("Save state changed after confirmation. Refresh and try again."))
            }
        }
        return .valid(record: rec, host: host)
    }

    public func pullSwitchToLocalNow(
        for id: String,
        deviceID: String,
        frozenRequest: SwitchManualActionRequest? = nil
    ) async -> SwitchSyncActionOutcome {
        guard !isBusyWithGame else {
            return .failed(hostText("Close the running game before modifying saves."))
        }
        let upper = id.uppercased()
        let folder = appFolder(for: id)
        let slot = effectivePlayerSlot(for: id)
        let saveURL = CloudSaveSyncCheck.saveURL(in: folder, slot: slot)
        // CR-11: Share the per-path mutex so multiple devices, cloud sync, or launches never modify the same folder concurrently.
        guard let pathLock = acquireSavePathLock(for: saveURL) else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { releaseSavePathLock(pathLock) }
        let opKey = "\(deviceID.lowercased()):\(upper)"
        guard switchBusyKeys.insert(opKey).inserted else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { switchBusyKeys.remove(opKey) }
        switchRefreshGenerationByGame[upper] = (switchRefreshGenerationByGame[upper] ?? 0) &+ 1

        guard !SaveArchiveService.hasPendingPullJournal(in: folder, slot: slot) else {
            return .failed(hostText("Launch this game once to finish syncing your previous cloud save before importing."))
        }
        let includeDevice = (slot == 1)
        let cloudFile = resolvedCloudFolderURL(for: id).map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: upper, slot: slot) }

        let validated = validateIOSSwitchWriteDevice(
            deviceID: deviceID,
            upperTitleID: upper,
            slot: slot,
            includeDevice: includeDevice,
            saveURL: saveURL,
            cloudFile: cloudFile,
            frozenRequest: frozenRequest
        )
        let rec: SwitchDeviceRecord
        let host: String
        switch validated {
        case .valid(let validatedRec, let validatedHost):
            rec = validatedRec
            host = validatedHost
        case .invalid(let msg):
            return .failed(msg)
        }

        let rootDir = switchSyncRootDirectory
        let transport = config.switchSyncTransport
        let now = config.now()

        // Phase 1: Snapshot local folder before download and verify frozen local/Switch expected hashes (R2-02); abort on any drift.
        let staging = folder.appendingPathComponent("\(saveURL.lastPathComponent).switch-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let initialLocalHash = await Task.detached(priority: .userInitiated) {
            CloudSaveSyncCheck.localSave(save: saveURL, includeDevice: includeDevice)?.hash
        }.value
        if let frozen = frozenRequest, frozen.expectedLocalHash != initialLocalHash {
            return .failed(hostText("Save state changed after confirmation. Refresh and try again."))
        }

        let stageResult: Result<(pulled: DMSyncArchiveResult, hash: String, effectiveScope: SwitchSyncScope), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let reg = try self.registryForSaveOperations(at: rootDir)
                let resolvedUID = try transport.resolveUserUID(device: rec, host: host, registry: reg)
                if let expUID = frozenRequest?.resolvedUID, !expUID.isEmpty,
                   resolvedUID.caseInsensitiveCompare(expUID) != .orderedSame {
                    throw SwitchSyncError.authorizationStale("Switch user changed after confirmation.")
                }
                var effectiveRec = rec
                if !resolvedUID.isEmpty {
                    effectiveRec.preferredUserUID = resolvedUID
                    try reg.updatePreferredUserUID(resolvedUID, forDeviceID: rec.deviceID)
                }
                let effectiveScope = SwitchSyncScope(
                    deviceID: effectiveRec.deviceID,
                    titleID: upper,
                    userUID: effectiveRec.preferredUserUID ?? "",
                    slot: slot,
                    includeDevice: includeDevice,
                    cloudFileURL: cloudFile
                )
                let relayURL = reg.relayArchiveURL(scope: effectiveScope)
                let (pulled, _) = try transport.pullTitle(device: effectiveRec, host: host, titleID: upper, includeDevice: includeDevice, to: relayURL)
                guard let pulledHash = pulled.snapshot.hash else {
                    throw SwitchSyncError.corruptArchive("Invalid DMSYNC1 archive.")
                }
                if let frozen = frozenRequest, let expSwitch = frozen.expectedSwitchHash, pulledHash != expSwitch {
                    throw SwitchSyncError.authorizationStale("Switch save changed after confirmation.")
                }
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                guard let unpacked = CloudSaveSyncCheck.readArchive(at: relayURL, into: staging),
                      unpacked.hash == pulledHash else {
                    throw SwitchSyncError.corruptArchive("Failed to unpack DMSYNC1 archive.")
                }
                return .success((pulled, pulledHash, effectiveScope))
            } catch {
                return .failure(error)
            }
        }.value

        let staged: (pulled: DMSyncArchiveResult, hash: String, effectiveScope: SwitchSyncScope)
        switch stageResult {
        case .success(let val):
            staged = val
        case .failure(let err):
            return .failed(describeSwitchError(err))
        }

        // CR-11: Re-check running state, active player, pending journal, and local snapshot on @MainActor before committing.
        guard !isBusyWithGame else {
            return .failed(hostText("Close the running game before modifying saves."))
        }
        guard effectivePlayerSlot(for: id) == slot else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        guard !SaveArchiveService.hasPendingPullJournal(in: folder, slot: slot) else {
            return .failed(hostText("Launch this game once to finish syncing your previous cloud save before importing."))
        }

        let commitResult: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let currentLocalHash = CloudSaveSyncCheck.localSave(save: saveURL, includeDevice: includeDevice)?.hash
                if currentLocalHash != initialLocalHash {
                    throw SwitchSyncError.hashMismatch(currentHash: currentLocalHash, message: "Local save changed during download.")
                }
                var createdLocalBackup: URL?
                if SaveArchiveService.hasLocalSaveEntries(in: folder, slot: slot) {
                    createdLocalBackup = try CloudSaveSyncCheck.backupLocalSave(in: folder, slot: slot, now: now, prune: false)
                }
                try CloudSaveSyncCheck.replaceSaveFolders(in: folder, from: staging, slot: slot)
                if let createdLocalBackup {
                    CloudSaveSyncCheck.pruneBackups(
                        in: CloudSaveSyncCheck.backupsRoot(in: folder, slot: slot),
                        side: "local",
                        protectedNames: [createdLocalBackup.lastPathComponent]
                    )
                }
                let reg = try SwitchDeviceRegistry(rootDirectory: rootDir)
                try reg.updateRelayMetadata(scope: staged.effectiveScope) { meta in
                    meta.lastLocalSyncedHash = staged.hash
                    meta.lastSwitchHash = staged.hash
                    meta.lastSyncDate = now
                    meta.switchSaved = staged.pulled.snapshot.saved
                    meta.files = staged.pulled.files
                    meta.bytes = staged.pulled.bytes
                    meta.hasDeviceSave = staged.pulled.hasDeviceSave
                    meta.hasSizeRecord = staged.pulled.hasSizeRecord
                }
                return .success(staged.pulled.files)
            } catch {
                return .failure(error)
            }
        }.value

        switch commitResult {
        case .success(let files):
            startBackupScan()
            await awaitBackupScan()
            await refreshSwitchSavesNow(for: id)
            return .succeeded(hostText("Pulled \(files) files from \(rec.deviceName)."))
        case .failure(let err):
            return .failed(describeSwitchError(err))
        }
    }

    public func pushLocalToSwitchNow(
        for id: String,
        deviceID: String,
        frozenRequest: SwitchManualActionRequest? = nil
    ) async -> SwitchSyncActionOutcome {
        guard !isBusyWithGame else {
            return .failed(hostText("Close the running game before modifying saves."))
        }
        let upper = id.uppercased()
        let folder = appFolder(for: id)
        let slot = effectivePlayerSlot(for: id)
        let saveURL = CloudSaveSyncCheck.saveURL(in: folder, slot: slot)
        guard let pathLock = acquireSavePathLock(for: saveURL) else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { releaseSavePathLock(pathLock) }
        let opKey = "\(deviceID.lowercased()):\(upper)"
        guard switchBusyKeys.insert(opKey).inserted else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { switchBusyKeys.remove(opKey) }
        switchRefreshGenerationByGame[upper] = (switchRefreshGenerationByGame[upper] ?? 0) &+ 1

        guard !SaveArchiveService.hasPendingPullJournal(in: folder, slot: slot) else {
            return .failed(hostText("Launch this game once to finish syncing your previous cloud save before importing."))
        }
        let includeDevice = (slot == 1)
        let cloudFile = resolvedCloudFolderURL(for: id).map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: upper, slot: slot) }

        let validated = validateIOSSwitchWriteDevice(
            deviceID: deviceID,
            upperTitleID: upper,
            slot: slot,
            includeDevice: includeDevice,
            saveURL: saveURL,
            cloudFile: cloudFile,
            frozenRequest: frozenRequest
        )
        let rec: SwitchDeviceRecord
        let host: String
        switch validated {
        case .valid(let validatedRec, let validatedHost):
            rec = validatedRec
            host = validatedHost
        case .invalid(let msg):
            return .failed(msg)
        }

        let rootDir = switchSyncRootDirectory
        let transport = config.switchSyncTransport
        let now = config.now()

        let result: Result<PushSaveOK, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let reg = try self.registryForSaveOperations(at: rootDir)
                let (resolvedUID, response, item) = try transport.queryTitleResolvingUID(
                    device: rec, host: host, titleID: upper, includeDevice: includeDevice, registry: reg
                )
                if let expUID = frozenRequest?.resolvedUID, !expUID.isEmpty,
                   resolvedUID.caseInsensitiveCompare(expUID) != .orderedSame {
                    throw SwitchSyncError.authorizationStale("Switch user changed after confirmation.")
                }
                var effectiveRec = rec
                if !resolvedUID.isEmpty {
                    effectiveRec.preferredUserUID = resolvedUID
                    try reg.updatePreferredUserUID(resolvedUID, forDeviceID: rec.deviceID)
                }
                let effectiveScope = SwitchSyncScope(
                    deviceID: effectiveRec.deviceID,
                    titleID: upper,
                    userUID: effectiveRec.preferredUserUID ?? "",
                    slot: slot,
                    includeDevice: includeDevice,
                    cloudFileURL: cloudFile
                )
                let relayURL = reg.relayArchiveURL(scope: effectiveScope)
                let tmpArchive = URL(fileURLWithPath: relayURL.path + ".push-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: tmpArchive) }
                guard let packed = DMSyncArchive.packSave(save: saveURL, titleID: upper, device: "iPhone", to: tmpArchive, includeDevice: includeDevice),
                      let packedHash = packed.snapshot.hash, packed.files > 0 else {
                    throw SaveArchiveFailure.nothingToExport
                }
                // R2-02: Verify the frozen local hash matches the actual packaged source so local edits during confirmation are rejected.
                if let frozen = frozenRequest, frozen.expectedLocalHash != packedHash {
                    throw SwitchSyncError.authorizationStale("Local save changed after confirmation.")
                }
                if item.busy || response.paused == true || !response.runningTitle.isEmpty {
                    throw SwitchSyncError.gameBusy("A game is running on Switch.")
                }
                if !item.error.isEmpty {
                    throw SwitchSyncError.remoteError(code: "ERR_QUERY", message: item.error)
                }
                // R2-02: Verify the current Switch state against frozen expectedSwitchHash rather than allowing a newly appeared version B.
                let actualSwitchHash: String? = item.hash.isEmpty ? nil : item.hash
                if let frozen = frozenRequest, frozen.expectedSwitchHash != actualSwitchHash {
                    throw SwitchSyncError.authorizationStale("Switch save changed after confirmation.")
                }
                guard let expectedNativeHash = DMSyncArchive.readArchive(at: tmpArchive, into: nil)?.canonicalNativeHash else {
                    throw SwitchSyncError.ioFailed("Could not verify the staged save.")
                }
                if item.exists && expectedNativeHash == item.hash {
                    try reg.updateRelayMetadata(scope: effectiveScope) { meta in
                        meta.lastLocalSyncedHash = item.hash
                        meta.lastSwitchHash = item.hash
                    }
                    return .success(PushSaveOK(hash: item.hash, generation: response.generation))
                }
                let casExpectedHash = frozenRequest?.expectedSwitchHash ?? item.hash

                // Routine manual push: reuse a matching local copy first and skip wireless purpose=backup pull on a miss.
                let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: folder, slot: slot)
                var createdSwitchBackup: URL?
                if item.exists && !item.hash.isEmpty {
                    let backup = try PrePushSwitchBackup.acquire(
                        expectedSwitchHash: item.hash,
                        includeDevice: includeDevice,
                        titleID: upper,
                        backupsRoot: backupsRoot,
                        cloudFile: cloudFile,
                        relayArchive: relayURL,
                        pullBackup: { dest in
                            let (pulledOld, _) = try transport.pullTitle(
                                device: effectiveRec,
                                host: host,
                                titleID: upper,
                                includeDevice: includeDevice,
                                purpose: "backup",
                                to: dest
                            )
                            return pulledOld.snapshot.hash ?? ""
                        },
                        backupMeta: SwitchBackupMetadata(
                            side: "switch", deviceID: effectiveRec.deviceID, deviceName: effectiveRec.deviceName,
                            playerSlot: slot, savedAt: now
                        ),
                        now: now,
                        beforeWrite: nil,
                        missPolicy: .skipWirelessPull,
                        fileManager: .default
                    )
                    createdSwitchBackup = backup?.backupDirectory
                }

                let ok = try transport.pushTitle(
                    device: effectiveRec,
                    host: host,
                    titleID: upper,
                    archiveURL: tmpArchive,
                    expectedHash: casExpectedHash,
                    includeDevice: includeDevice
                )
                guard ok.hash == expectedNativeHash else {
                    _ = try? reg.updateRelayMetadata(scope: effectiveScope) { meta in
                        meta.lastSwitchHash = ok.hash
                    }
                    throw SwitchSyncError.protocolError("Switch post-commit hash (\(ok.hash)) disagreed with expected save hash (\(expectedNativeHash)).")
                }
                if let createdSwitchBackup {
                    SwitchSaveBackup.pruneBackups(
                        in: backupsRoot,
                        side: "switch",
                        keep: SwitchSaveBackup.keepBackups,
                        protectedNames: [createdSwitchBackup.lastPathComponent]
                    )
                }
                _ = DMSyncArchive.publishVerifiedArchive(from: tmpArchive, to: relayURL, expectedTitleID: upper)
                try reg.updateRelayMetadata(scope: effectiveScope) { meta in
                    meta.lastLocalSyncedHash = ok.hash
                    meta.lastSwitchHash = ok.hash
                    meta.lastSyncDate = now
                    meta.switchSaved = packed.snapshot.saved
                    meta.files = packed.files
                    meta.bytes = packed.bytes
                    meta.hasDeviceSave = packed.hasDeviceSave
                    meta.hasSizeRecord = packed.hasSizeRecord
                }
                return .success(ok)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success:
            startBackupScan()
            await awaitBackupScan()
            await refreshSwitchSavesNow(for: id)
            return .succeeded(hostText("Pushed save to \(rec.deviceName)."))
        case .failure(let err):
            return .failed(describeSwitchError(err))
        }
    }

    public func relaySyncSwitchWithCloudNow(
        for id: String,
        deviceID: String,
        preferSwitch: Bool?,
        expectedSnapshots: SwitchSyncExpectedSnapshots? = nil,
        frozenRequest: SwitchManualActionRequest? = nil
    ) async -> SwitchSyncActionOutcome {
        guard !isBusyWithGame else {
            return .failed(hostText("Close the running game before modifying saves."))
        }
        let upper = id.uppercased()
        let folder = appFolder(for: id)
        let slot = effectivePlayerSlot(for: id)
        let saveURL = CloudSaveSyncCheck.saveURL(in: folder, slot: slot)
        guard let pathLock = acquireSavePathLock(for: saveURL) else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { releaseSavePathLock(pathLock) }
        let opKey = "\(deviceID.lowercased()):\(upper)"
        guard switchBusyKeys.insert(opKey).inserted else {
            return .failed(hostText("Another save operation is already in progress."))
        }
        defer { switchBusyKeys.remove(opKey) }
        switchRefreshGenerationByGame[upper] = (switchRefreshGenerationByGame[upper] ?? 0) &+ 1

        guard case .enabled(let cloudFolder) = resolveCloudConfigState(for: id) else {
            return .failed(hostText("Choose an iCloud Drive folder in Settings first."))
        }
        let includeDevice = (slot == 1)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: slot)

        let validated = validateIOSSwitchWriteDevice(
            deviceID: deviceID,
            upperTitleID: upper,
            slot: slot,
            includeDevice: includeDevice,
            saveURL: saveURL,
            cloudFile: cloudFile,
            frozenRequest: frozenRequest
        )
        let rec: SwitchDeviceRecord
        let host: String
        switch validated {
        case .valid(let validatedRec, let validatedHost):
            rec = validatedRec
            host = validatedHost
        case .invalid(let msg):
            return .failed(msg)
        }

        let lowerID = deviceID.lowercased()
        let rootDir = switchSyncRootDirectory
        let transport = config.switchSyncTransport
        let nowDate = config.now()
        // CODE-13: Always create the slot's standard `<save>-backups/` root; reject writes explicitly if creation fails.
        let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: folder, slot: slot)
        let resolution: SwitchSyncConflictResolution? = preferSwitch.map { $0 ? .preferSwitch : .preferCloud }
        let matchedRow = switchRowsByGame[upper]?.first(where: { $0.deviceID.lowercased() == lowerID })

        // CODE-01 + R2-02: Use the pre-confirmation frozen request snapshot and reject when missing or stale instead of re-reading disk.
        let boundSnapshots: SwitchSyncExpectedSnapshots?
        if let frozen = frozenRequest {
            boundSnapshots = SwitchSyncExpectedSnapshots(cloudHash: frozen.expectedCloudHash, switchHash: frozen.expectedSwitchHash)
        } else if let expectedSnapshots {
            boundSnapshots = expectedSnapshots
        } else if let matchedRow {
            boundSnapshots = SwitchSyncExpectedSnapshots(cloudHash: matchedRow.cloudHash, switchHash: matchedRow.switchHash)
        } else if resolution != nil {
            return .failed(hostText("Save state changed after confirmation. Refresh and try again."))
        } else {
            boundSnapshots = nil
        }

        let authorization: SwitchManualWriteAuthorization? = {
            guard let resolution, let expected = boundSnapshots else { return nil }
            let expectedSwitch: SwitchExpectedEntityState = expected.switchHash.map { .present(hash: $0) } ?? .absent
            let expectedCloud: SwitchExpectedEntityState
            if let frozen = frozenRequest {
                if frozen.cloudWasCorrupt {
                    expectedCloud = .corrupt(rawFileSHA256: frozen.expectedCloudCorruptRawSHA256)
                } else {
                    expectedCloud = frozen.expectedCloudHash.map { .present(hash: $0) } ?? .absent
                }
            } else if matchedRow?.cloudCorrupt == true {
                expectedCloud = .corrupt(rawFileSHA256: matchedRow?.cloudCorruptRawSHA256)
            } else {
                expectedCloud = expected.cloudHash.map { .present(hash: $0) } ?? .absent
            }
            return SwitchManualWriteAuthorization(
                direction: resolution == .preferSwitch ? .switchToCloud : .cloudToSwitch,
                deviceID: rec.deviceID,
                expectedUserUID: frozenRequest?.resolvedUID ?? rec.preferredUserUID,
                titleID: upper,
                slot: slot,
                includeDevice: includeDevice,
                localSavePath: saveURL.path,
                cloudFilePath: cloudFile.path,
                expectedSwitchState: expectedSwitch,
                expectedCloudState: expectedCloud,
                backupsRootPath: backupsRoot.path
            )
        }()

        let result: Result<SwitchTitleSyncOutcome, Error> = await Task.detached(priority: .userInitiated) {
            let scoped = cloudFolder.startAccessingSecurityScopedResource()
            defer { if scoped { cloudFolder.stopAccessingSecurityScopedResource() } }
            do {
                let reg = try self.registryForSaveOperations(at: rootDir)
                let outcome = try transport.relaySyncWithCloud(
                    device: rec,
                    host: host,
                    titleID: upper,
                    registry: reg,
                    cloudFolder: cloudFolder,
                    slot: slot,
                    includeDevice: includeDevice,
                    resolution: resolution,
                    expectedSnapshots: boundSnapshots,
                    authorization: authorization,
                    directionPolicy: .bidirectional,
                    backupHooks: SwitchSyncBackupHooks(
                        backupsRoot: backupsRoot,
                        requireExplicitBackupsRoot: true,
                        deviceID: rec.deviceID,
                        deviceName: rec.deviceName,
                        playerSlot: slot,
                        now: { nowDate }
                    )
                )
                return .success(outcome)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let outcome):
            switch outcome {
            case .pulledFromSwitchToCloud, .pushedFromCloudToSwitch:
                startBackupScan()
                await awaitBackupScan()
            default:
                break
            }
            await refreshSwitchSavesNow(for: id)
            switch outcome {
            case .alreadyInStep, .skippedLocalNewer, .skippedRemoteNewer:
                return .succeeded(hostText("Switch and iCloud saves are already in step."))
            case .pulledFromSwitchToCloud(_, let files):
                return .succeeded(hostText("Synced \(files) files from \(rec.deviceName) to iCloud."))
            case .pushedFromCloudToSwitch:
                return .succeeded(hostText("Pushed iCloud save to \(rec.deviceName)."))
            case .skippedBusy:
                return .failed(hostText("Close the running game on Switch first."))
            case .skippedRemoteMissingContainer:
                return .failed(hostText("No save was found on Switch for this game."))
            case .conflict(let cloudHash, let switchHash):
                return .conflict(cloudHash: cloudHash, switchHash: switchHash)
            }
        case .failure(let err):
            return .failed(describeSwitchError(err))
        }
    }

    // MARK: - Helpers

    /// CODE-02: Clearly distinguishes enabled cloud folder, invalid bookmark (`configInvalid`), and explicitly disabled (`disabled`).
    private enum IOSCloudConfigState: Equatable {
        case enabled(URL)
        case configInvalid
        case disabled
    }

    private func resolveCloudConfigState(for id: String) -> IOSCloudConfigState {
        switch cloudSaves(id) {
        case .own(let url), .shell(let url): return .enabled(url)
        case .stale: return .configInvalid
        case .off, .none: return .disabled
        }
    }

    private func resolvedCloudFolderURL(for id: String) -> URL? {
        if case .enabled(let url) = resolveCloudConfigState(for: id) { return url }
        return nil
    }

    private func makeSwitchRow(
        record: SwitchDeviceRecord,
        online: DiscoveredSwitch?,
        isBusy: Bool,
        isPaused: Bool = false,
        runningTitle: String,
        switchHash: String?,
        cloudHash: String? = nil,
        switchSaved: Date?,
        switchBytes: UInt64,
        switchFiles: Int = 0,
        compareHash: String?,
        baseHash: String?,
        hasCloudRelay: Bool,
        cloudConfigInvalid: Bool = false,
        cloudCorrupt: Bool = false,
        isFromOfflineCache: Bool = true,
        isFreshQuery: Bool = false,
        authFailed: Bool = false,
        errorMessage: String? = nil
    ) -> SwitchGameRowState {
        Self.buildRowState(
            record: record,
            online: online,
            isOnline: online != nil,
            isBusy: isBusy,
            isPaused: isPaused,
            runningTitle: runningTitle,
            switchHash: switchHash,
            cloudHash: cloudHash,
            switchSaved: switchSaved,
            switchBytes: switchBytes,
            switchFiles: switchFiles,
            compareHash: compareHash,
            baseHash: baseHash,
            hasCloudRelay: hasCloudRelay,
            cloudConfigInvalid: cloudConfigInvalid,
            cloudCorrupt: cloudCorrupt,
            isFromOfflineCache: isFromOfflineCache,
            isFreshQuery: isFreshQuery,
            authFailed: authFailed,
            errorMessage: errorMessage,
            locale: activeHostLocale
        )
    }

    private nonisolated static func buildRowState(
        record: SwitchDeviceRecord,
        online: DiscoveredSwitch?,
        isOnline: Bool,
        isBusy: Bool,
        isPaused: Bool = false,
        runningTitle: String,
        switchHash: String?,
        cloudHash: String? = nil,
        switchSaved: Date?,
        switchBytes: UInt64,
        switchFiles: Int = 0,
        compareHash: String?,
        baseHash: String?,
        hasCloudRelay: Bool,
        cloudConfigInvalid: Bool = false,
        cloudCorrupt: Bool = false,
        isFromOfflineCache: Bool = false,
        isFreshQuery: Bool? = nil,
        authFailed: Bool = false,
        errorMessage: String? = nil,
        resolvedUID: String? = nil,
        slot: Int = 1,
        includeDevice: Bool = true,
        localSavePath: String? = nil,
        localHash: String? = nil,
        cloudFilePath: String? = nil,
        cloudCorruptRawSHA256: String? = nil,
        backupsRootPath: String? = nil,
        locale: Locale
    ) -> SwitchGameRowState {
        let localSnap = DMSyncSnapshot(hash: compareHash)
        let switchSnap = DMSyncSnapshot(hash: switchHash)
        let consistency: SwitchSaveConsistencyTag
        if hasCloudRelay && cloudCorrupt {
            consistency = .conflict
        } else if (compareHash ?? "").isEmpty && (switchHash ?? "").isEmpty {
            consistency = .noSave
        } else {
            switch ThreeWaySync.decide(local: localSnap, baseHash: baseHash, remote: switchSnap) {
            case .same: consistency = .synced
            case .onlyRemoteChanged: consistency = .switchNewer
            case .onlyLocalChanged, .noRemoteSave: consistency = .localOrCloudNewer
            case .bothChanged, .missingRemoteSave, .missingLocalSave, .unreadable: consistency = .conflict
            }
        }
        let savedLabel: String? = switchSaved.map { date in
            let df = DateFormatter()
            df.locale = locale
            df.dateStyle = .short
            df.timeStyle = .short
            return df.string(from: date)
        }
        let sizeLabel: String? = switchBytes > 0
            ? ByteCountFormatter.string(fromByteCount: Int64(min(switchBytes, UInt64(Int64.max))), countStyle: .file)
            : nil
        let hasSave = !(switchHash ?? "").isEmpty || switchFiles > 0 || switchBytes > 0
        let hasCloudSave = !(cloudHash ?? "").isEmpty
        return SwitchGameRowState(
            deviceID: record.deviceID,
            deviceName: record.displayName(discoveredName: online?.deviceName),
            model: online?.model ?? record.model,
            isOnline: isOnline,
            isBusy: isBusy,
            isPaused: isPaused,
            runningTitle: runningTitle,
            hasSwitchSave: hasSave,
            hasCloudSave: hasCloudSave,
            switchHash: switchHash,
            cloudHash: cloudHash,
            savedLabel: savedLabel,
            sizeLabel: sizeLabel,
            consistency: consistency,
            hasCloudRelay: hasCloudRelay,
            cloudConfigInvalid: cloudConfigInvalid,
            cloudCorrupt: cloudCorrupt,
            isFromOfflineCache: isFromOfflineCache,
            isFreshQuery: isFreshQuery,
            authFailed: authFailed,
            errorMessage: errorMessage,
            resolvedUID: resolvedUID ?? record.preferredUserUID,
            slot: slot,
            includeDevice: includeDevice,
            localSavePath: localSavePath,
            localHash: localHash,
            cloudFilePath: cloudFilePath,
            cloudCorruptRawSHA256: cloudCorruptRawSHA256,
            backupsRootPath: backupsRootPath
        )
    }

    private nonisolated static func isOfflineSwitchError(_ error: Error) -> Bool {
        (error as? SwitchSyncError)?.isTransportFailure == true
    }

    private nonisolated static func formatSwitchError(_ error: Error) -> String {
        if let syncErr = error as? SwitchSyncError {
            if let reason = syncErr.authFailureReason {
                switch reason {
                case .deviceIDMismatch:
                    return hostText("The Switch at this address has a different device ID.")
                case .missingLinkKey:
                    return hostText("This Switch does not have a link key configured yet.")
                case .keyMismatch, .serverProofMismatch:
                    return hostText("Switch rejected the link key.")
                }
            }
            switch syncErr {
            case .gameBusy: return hostText("Close the running game on Switch first.")
            case .paused: return hostText("Sync is paused on Switch.")
            case .quotaExceeded: return hostText("The save archive exceeds the size limit.")
            case .unauthorized, .serverAuthenticationFailed: return hostText("Switch rejected the link key.")
            case .hashMismatch: return hostText("Both Switch and local saves changed.")
            case .authorizationStale: return hostText("Save state changed after confirmation. Refresh and try again.")
            case .notFound: return hostText("No save was found on Switch for this game.")
            case .corruptArchive: return hostText("The save archive failed integrity verification.")
            default: return hostText("Switch sync failed: \(String(describing: syncErr))")
            }
        }
        if let archiveErr = error as? SaveArchiveFailure, archiveErr == .nothingToExport {
            return hostText("This game has no save to export yet.")
        }
        return hostText("Switch sync failed: \(error.localizedDescription)")
    }

    // MARK: - r12: Transient transport error classification and bounded same-gen beacon recovery

    nonisolated static func isRetryableIOSTransportError(_ error: Error) -> Bool {
        guard let syncErr = error as? SwitchSyncError else { return false }
        if case .invalidAddress = syncErr { return false }
        return syncErr.isTransportFailure
    }

    /// Checks whether pending beacon sync items can be scheduled immediately, enforcing cooldown and retry caps for transient failures.
    func canDispatchPendingBeaconSync(for lowerID: String, at ts: Date) -> Bool {
        if switchPendingBeaconFullSyncDevices.contains(lowerID) {
            return true
        }
        guard let pending = switchPendingBeaconSyncTitles[lowerID], !pending.isEmpty else {
            return false
        }
        let recoveryOnly = switchPendingTransientRecoveryTitles[lowerID] ?? []
        let freshTitles = pending.subtracting(recoveryOnly)
        if !freshTitles.isEmpty {
            return true
        }
        var eligible = false
        for title in recoveryOnly.sorted() {
            let key = "\(lowerID):\(title)"
            let used = switchTransientRecoveryCountByDeviceTitle[key] ?? 0
            guard used < switchMaxTransientRecoveryRetries else { continue }
            if let lastAt = switchLastTransientRecoveryAttemptAt[key] {
                let elapsed = ts.timeIntervalSince(lastAt)
                if elapsed >= 0 && elapsed < switchTransientRecoveryCooldownSeconds {
                    continue
                }
            }
            switchTransientRecoveryCountByDeviceTitle[key] = used + 1
            switchLastTransientRecoveryAttemptAt[key] = ts
            eligible = true
            diagLog.record(
                component: "ios.autosync",
                event: "transient_recovery_triggered",
                trigger: "steady_heartbeat",
                fields: ["deviceID": lowerID, "titleID": title, "attempt": String(used + 1)]
            )
        }
        return eligible
    }

    /// Recovers pending transient-failure intents after cooldown expires on a steady same-state/same-gen heartbeat.
    func maybeRecoverPendingSyncOnBeacon(for item: DiscoveredSwitch, at ts: Date) {
        let lower = item.deviceID.lowercased()
        guard switchIsInForeground,
              !isBusyWithGame,
              shellSettings.autoSyncSwitchOnForeground,
              !item.paused,
              item.activeTitle == nil,
              switchAuthFailureByDevice[lower] == nil,
              switchBeaconAutoSyncTask == nil,
              switchForegroundAutoSyncTask == nil,
              !(switchPendingTransientRecoveryTitles[lower]?.isEmpty ?? true) else {
            return
        }
        if canDispatchPendingBeaconSync(for: lower, at: ts) {
            scheduleBeaconAutoSwitchRelay()
        }
    }

    // MARK: - B03 (iOS): Bounded retry after cooldown and circuit break

    func scheduleDeferredSwitchWakeRetry(deviceID lowerID: String, after delay: TimeInterval) {
        guard switchDeferredWakeRetryTaskByDevice[lowerID] == nil else { return }
        let used = switchDeferredWakeRetryCountByDevice[lowerID] ?? 0
        guard used < switchMaxDeferredWakeRetries else {
            diagLog.record(
                level: "warning",
                component: "ios.wake",
                event: "wake_deferred_retry_exhausted",
                trigger: "retry_cap",
                fields: ["deviceID": lowerID, "attempts": String(used)]
            )
            return
        }
        switchDeferredWakeRetryCountByDevice[lowerID] = used + 1
        let sleepNs = UInt64(max(0.05, delay) * 1_000_000_000)
        switchDeferredWakeRetryTaskByDevice[lowerID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNs)
            guard !Task.isCancelled, let self else { return }
            self.switchDeferredWakeRetryTaskByDevice.removeValue(forKey: lowerID)
            guard self.switchIsInForeground,
                  !self.isBusyWithGame,
                  self.shellSettings.autoSyncSwitchOnForeground,
                  self.switchDeferredWakeSweepNeededByDevice.remove(lowerID) != nil,
                  self.switchAuthFailureByDevice[lowerID] == nil,
                  let online = self.onlineSwitchByID[lowerID],
                  !online.paused,
                  online.activeTitle == nil else { return }
            self.switchLastWakeSweepAtByDevice.removeValue(forKey: lowerID)
            self.switchPendingBeaconFullSyncDevices.insert(lowerID)
            self.diagLog.record(
                component: "ios.wake",
                event: "wake_deferred_retry_fired",
                trigger: "cooldown_elapsed",
                fields: ["deviceID": lowerID, "attempt": String(used + 1)]
            )
            self.scheduleBeaconAutoSwitchRelay()
        }
    }

    // MARK: - B15: True cloud save timestamp and last sync result (separate from latest local backup)

    func recordCloudSyncNote(for titleID: String, text: String) {
        lastCloudSyncNoteByTitle[titleID] = text
        details = entries.map(detail(for:))
    }

    func invalidateCloudArchiveMetadata(for titleID: String) {
        cloudArchiveStateLoadedTitles.remove(titleID)
        cloudArchiveScanTaskByTitle[titleID]?.cancel()
        cloudArchiveScanTaskByTitle.removeValue(forKey: titleID)
    }

    func scheduleCloudArchiveMetadataReadIfNeeded(for titleID: String, cloudFolder: URL) {
        guard !cloudArchiveStateLoadedTitles.contains(titleID),
              cloudArchiveScanTaskByTitle[titleID] == nil else { return }
        cloudArchiveStateLoadedTitles.insert(titleID)
        let upper = titleID.uppercased()
        let slot = effectivePlayerSlot(for: titleID)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: upper, slot: slot)
        let task = Task { @MainActor [weak self] in
            let savedDate: Date? = await Task.detached(priority: .utility) {
                let scoped = cloudFolder.startAccessingSecurityScopedResource()
                defer { if scoped { cloudFolder.stopAccessingSecurityScopedResource() } }
                guard let parsed = DMSyncArchive.readArchive(at: cloudFile, into: nil),
                      let dt = parsed.snapshot.saved,
                      dt.timeIntervalSince1970 > 0 else {
                    return nil
                }
                return dt
            }.value
            guard let self else { return }
            self.cloudArchiveScanTaskByTitle.removeValue(forKey: titleID)
            let changed = self.cloudArchiveSavedAtByTitle[titleID] != savedDate
            if let savedDate {
                self.cloudArchiveSavedAtByTitle[titleID] = savedDate
            } else {
                self.cloudArchiveSavedAtByTitle.removeValue(forKey: titleID)
            }
            if changed {
                self.details = self.entries.map(self.detail(for:))
            }
        }
        cloudArchiveScanTaskByTitle[titleID] = task
    }

    private func describeSwitchError(_ error: Error) -> String {
        Self.formatSwitchError(error)
    }
}
