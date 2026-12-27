import Combine
import Foundation
import os
import NXCore
import SwitchSaveSync

let switchSyncLog = Logger(subsystem: "org.nxnative.NSPortBuilder", category: "SwitchSync")

/// Cloud version echo-suppression key scoped by `(cloudPath, slot, deviceID)` (CODE-03).
struct CloudRelayTargetKey: Hashable, Sendable {
    let cloudPath: String
    let slot: Int
    let deviceID: String
}

/// Queued resource-serialized sync request (CODE-04 + CODE-05 + R2-03: binds slot, path, UID, and config generation).
struct PendingAutoSyncIntent: Equatable, Sendable {
    let deviceID: String
    let titleID: String
    let fallbackHost: String
    var directionPolicy: SwitchSyncDirectionPolicy
    let slot: Int
    let localSavePath: String
    let cloudFolderPath: String?
    let expectedUserUID: String?
    let enqueuedConfigGeneration: UInt64
}

/// Floating toast event displayed by the app-level top HUD instead of stacking under modal rows.
package struct SwitchSuccessToast: Equatable, Identifiable, Sendable {
    package let id: UUID
    package let titleID: String
    package let text: String
    package let symbol: String

    package init(id: UUID = UUID(), titleID: String, text: String, symbol: String = "checkmark.circle.fill") {
        self.id = id
        self.titleID = titleID
        self.text = text
        self.symbol = symbol
    }
}

/// Mac state store for multiple Switches, LAN/hotspot discovery, direct transfers, cloud relay sync, and DBI MTP deployment.
@MainActor package final class SwitchSyncStore: ObservableObject {
    @Published package internal(set) var devices: [SwitchDeviceRecord] = []
    @Published package internal(set) var discovered: [DiscoveredSwitch] = []
    @Published package internal(set) var onlineByID: [String: DiscoveredSwitch] = [:]
    @Published package internal(set) var titleStatuses: [String: [SwitchGameDeviceStatus]] = [:]
    @Published package internal(set) var discovering = false
    @Published package internal(set) var busyKeys: Set<String> = []
    @Published package internal(set) var deploying = false
    /// CODE-12: Device ID currently being deployed/updated/key-synced (empty for new device or idle); blocks deleting that device.
    @Published package internal(set) var deployingDeviceID: String?
    @Published package var lastDeployMessage: (text: String, ok: Bool)?
    @Published package var lastSyncMessageByTitle: [String: (text: String, ok: Bool)] = [:]
    /// Latest sync-success toast event driving the top HUD banner.
    @Published package internal(set) var lastSuccessToast: SwitchSuccessToast?
    /// CR-24 + CODE-09: Exact last auth failure reason and message per device, guarded by `authGenerationByDevice`.
    @Published package internal(set) var authFailureMessageByID: [String: String] = [:]
    @Published package internal(set) var authFailureReasonByID: [String: SwitchAuthFailureReason] = [:]
    /// CODE-05: Config generation incremented on player/folder/cloud changes so stale queued intents drop on dequeue.
    @Published package internal(set) var configGeneration: UInt64 = 1

    package let rootDirectory: URL
    package let diagLog: SyncDiagnosticLog
    package var autoSyncContextProvider: (@MainActor (String) -> SwitchAutoSyncContext?)?
    package var cloudEnabledContextsProvider: (@MainActor () -> [SwitchAutoSyncContext])?
    /// Global cloud saves folder or the individual games' cloud folders for device manifests.
    package var cloudFolderProvider: (@MainActor () -> [URL])?
    package var beaconTTL: TimeInterval = 11.0
    package var autoSyncDebounceSeconds: TimeInterval = 0.4
    /// Short delay before the first TCP sync/refresh right after a Switch game exit or idle gen bump.
    package var gameExitSyncDelaySeconds: TimeInterval = 1.0
    package var cloudChangeDebounceSeconds: TimeInterval = 0.6
    package var wakeSyncDebounceSeconds: TimeInterval = 2.0
    /// B03: Minimum cooldown (seconds) between consecutive dark-wake sweeps for the same device and endpoint; real IP/port changes bypass immediately.
    package var wakeSweepCooldownSeconds: TimeInterval = 45.0
    package var maxDeferredWakeRetries: Int = 2
    package var allowAutoBidirectionalRecheck: Bool = true
    package var lockRetryAttempts: Int = 3
    package var lockRetryDelaySeconds: TimeInterval = 0.08
    /// Per-device TCP session serializer (exclusive per deviceID, parallel across devices).
    let deviceSessionCoordinator = SwitchDeviceSessionCoordinator()
    var lastRemoteNewerRecheckKey: String?
    var lastRemoteNewerRecheckAt: Date?
    /// Allows tests to force registry load failures to verify CODE-12 (`registry == nil` returns false).
    package var simulateUnavailableRegistry = false

    let localizer: Localizer
    let transport: any SwitchSyncClientTransport
    let mtpTransportFactory: @Sendable () -> any SwitchMTPTransport
    private let repoPathProvider: @MainActor () -> String
    let onSaveChanged: @MainActor () -> Void
    let now: @Sendable () -> Date
    private var registry: SwitchDeviceRegistry?

    var lastSeenAtByID: [String: Date] = [:]
    var lastRunningTitleByID: [String: String] = [:]
    var lastPlayedByID: [String: String] = [:]
    /// CODE-09: Per-device auth generation preventing late successes from clearing newer auth failures.
    var authGenerationByDevice: [String: UInt64] = [:]
    /// R2-03: Pending game-exit bidirectional intents retained across disconnects/busy states (bound to original slot/path/UID/generation).
    var pendingAutoRelayIntentsByDevice: [String: [String: PendingAutoSyncIntent]] = [:]
    var pendingAutoPushTitlesByDevice: [String: Set<String>] = [:]
    /// CODE-04 + R2-03: Deferred items retained while Mac is busy (game running or `.pull` journal), invalidated on generation change.
    var pendingMacBusyByKey: [String: PendingAutoSyncIntent] = [:]
    /// R3-04: Read-only refresh scope key used to coalesce in-flight queries per `(titleID, scope)`.
    struct RefreshScopeKey: Hashable, Sendable {
        let titleID: String
        let localSavePath: String
        let cloudFilePath: String?
        let slot: Int
        let includeDevice: Bool
        let cloudConfigInvalidReason: String?
    }

    struct PendingFollowUpRefresh {
        let localSave: URL
        let cloudFile: URL?
        let slot: Int
        let includeDevice: Bool
        let cloudConfigInvalidReason: String?
    }

    var refreshGenerationByTitle: [String: UInt64] = [:]
    /// R3-04: Tracks in-flight read-only refresh tasks and scopes per titleID so rapid beacons do not kill active queries.
    var inFlightReadRefreshByTitle: [String: (scope: RefreshScopeKey, gen: UInt64, task: Task<Void, Never>)] = [:]
    /// R3-04: Coalesces at most one follow-up refresh when a beacon arrives mid-query.
    var pendingFollowUpRefreshByTitle: [String: PendingFollowUpRefresh] = [:]
    /// R3-04: Minimum throttle interval (seconds) for beacon follow-up refreshes (default 0.4s).
    package var beaconRefreshThrottleInterval: TimeInterval = 0.4
    /// R4-02: Bounded backoff retry counts for transient `ioFailed` within beacon TTL, reset on success.
    var transientResetRetryCountByKey: [String: Int] = [:]
    let maxTransientResetRetries: Int = 3
    /// Bounded compact backoff delay schedule for transient auto-sync transport errors (default 2x: 1s / 2s).
    package var autoSyncTransientRetryDelays: [TimeInterval] = [1.0, 2.0]
    var autoSyncTransientRetryCountByKey: [String: Int] = [:]
    var pendingAutoSyncRetryTasks: [String: Task<Void, Never>] = [:]
    var pendingAutoSyncRetryIntentByKey: [String: PendingAutoSyncIntent] = [:]
    /// R3-04: Titles currently visible in open UI; when non-empty, passive beacons refresh only visible titles.
    package var activeVisibleTitleIDs: Set<String> = []
    var discoverGeneration: UInt64 = 0
    var beaconListener: LanBeaconListener?
    var presenceTimer: Timer?
    var probingOfflineDeviceIDs: Set<String> = []
    var pendingAutoSyncTasks: [String: Task<Void, Never>] = [:]
    var pendingAutoSyncPolicyByKey: [String: SwitchSyncDirectionPolicy] = [:]
    /// R2-03: Original context snapshot bound to each pending debounce task so disconnects keep slot/path/UID/generation.
    var pendingAutoSyncIntentByKey: [String: PendingAutoSyncIntent] = [:]
    /// CODE-11: Tracks active auto-sync tasks so stop() can cancel them together.
    var activeAutoSyncTasks: [String: Task<Void, Never>] = [:]
    var activeAutoSyncTokens: [String: UUID] = [:]
    var pendingWakeSyncTasks: [String: Task<Void, Never>] = [:]
    var lastWakeSweepAtByDevice: [String: Date] = [:]
    var lastWakeSweepGenByDevice: [String: UInt64] = [:]
    var lastWakeSweepEndpointByDevice: [String: String] = [:]
    var lastWakeSweepAttemptByEndpoint: [String: Date] = [:]
    var wakeSweepAbortReasonByDevice: [String: String] = [:]
    var deferredWakeSweepNeededByDevice: Set<String> = []
    var deferredWakeRetryTaskByDevice: [String: Task<Void, Never>] = [:]
    var deferredWakeRetryCountByDevice: [String: Int] = [:]
    /// CODE-04: Coalesces dirty titles and full-scan flag so one task never cancels another.
    var pendingCloudWatcherScanTask: Task<Void, Never>?
    var pendingDirtyCloudTitles: Set<String> = []
    var pendingFullCloudScan = false
    var pendingForceCloudTitles: Set<String> = []
    /// CODE-03: Last completed raw cloud archive hash keyed by `(cloudPath, slot, deviceID)`.
    var processedCloudHashByTarget: [CloudRelayTargetKey: String] = [:]
    /// CODE-05: Serializes cross-device writes/syncs targeting the same normalized save or cloud path.
    var activeResourceLocks: Set<String> = []
    var resourceWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    var isNotifyingOwnSaveChange = false
    /// Echo-suppression digest and re-entrancy guard for paired Switch manifest cloud sync.
    var lastObservedCloudManifestsByFolder: [URL: SwitchDeviceCloudManifestObservation] = [:]
    let deviceManifestRetry = SwitchDeviceManifestRetry()
    var activeDeviceManifestSyncTask: Task<[SwitchDeviceCloudSyncResult], Never>?
    var deviceManifestSyncPendingFollowUp = false
    var deviceManifestSyncFollowUpTriggerDiscovery = false
    let cloudWatcher: CloudDirectoryWatcher

    deinit {
        presenceTimer?.invalidate()
        beaconListener?.stop()
        cloudWatcher.stop()
    }

    package init(
        localizer: Localizer,
        rootDirectory: URL? = nil,
        transport: any SwitchSyncClientTransport = LiveSwitchSyncTransport(),
        mtpTransportFactory: @escaping @Sendable () -> any SwitchMTPTransport = { OpenMTPKalamTransport() },
        repoPath: @escaping @MainActor () -> String = { "" },
        onSaveChanged: @escaping @MainActor () -> Void = {},
        now: @escaping @Sendable () -> Date = { Date() },
        maxWatchedFDs: Int = CloudDirectoryWatcher.defaultMaxWatchedFDs,
        cloudWatcherFallbackInterval: TimeInterval = CloudDirectoryWatcher.defaultFallbackScanInterval
    ) {
        self.localizer = localizer
        let resolvedRoot = rootDirectory ?? Self.defaultRootDirectory()
        self.rootDirectory = resolvedRoot
        self.diagLog = SyncDiagnosticLog(
            logFileURL: resolvedRoot.appendingPathComponent("logs/switch-sync-diag.log", isDirectory: false),
            now: now
        )
        self.transport = transport
        self.mtpTransportFactory = mtpTransportFactory
        self.repoPathProvider = repoPath
        self.onSaveChanged = onSaveChanged
        self.now = now
        self.cloudWatcher = CloudDirectoryWatcher(
            maxWatchedFDs: maxWatchedFDs,
            fallbackScanInterval: cloudWatcherFallbackInterval
        )
        reloadRegistry()
    }

    package static func defaultRootDirectory() -> URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("NX2Apple/switch-sync", isDirectory: true)
    }

    package func exportDiagnosticLog(to destinationURL: URL) throws {
        try diagLog.export(to: destinationURL)
    }

    package func reloadRegistry() {
        guard !simulateUnavailableRegistry else {
            self.registry = nil
            self.devices = []
            return
        }
        do {
            let reg = try SwitchDeviceRegistry(rootDirectory: rootDirectory)
            self.registry = reg
            self.devices = reg.allDevices()
        } catch {
            self.registry = nil
            self.devices = []
        }
    }

    /// CODE-05 + R2-03 + R3-04: Increments config generation on player, path, or cloud changes,
    /// invalidating in-flight refreshes and all queued intents from older configurations or players.
    package func bumpConfigGeneration() {
        configGeneration &+= 1
        for task in activeAutoSyncTasks.values { task.cancel() }
        for key in Array(refreshGenerationByTitle.keys) {
            refreshGenerationByTitle[key] = (refreshGenerationByTitle[key] ?? 0) &+ 1
        }
        inFlightReadRefreshByTitle.removeAll()
        pendingFollowUpRefreshByTitle.removeAll()
        transientResetRetryCountByKey.removeAll()
        autoSyncTransientRetryCountByKey.removeAll()
        for task in pendingAutoSyncRetryTasks.values {
            task.cancel()
        }
        pendingAutoSyncRetryTasks.removeAll()
        pendingAutoSyncRetryIntentByKey.removeAll()
        for task in pendingAutoSyncTasks.values {
            task.cancel()
        }
        pendingAutoSyncTasks.removeAll()
        pendingAutoSyncPolicyByKey.removeAll()
        pendingAutoSyncIntentByKey.removeAll()
        for task in pendingWakeSyncTasks.values {
            task.cancel()
        }
        pendingWakeSyncTasks.removeAll()
        pendingMacBusyByKey.removeAll()
        pendingAutoRelayIntentsByDevice.removeAll()
        pendingAutoPushTitlesByDevice.removeAll()
    }

    /// R3-04: Increments title generation and clears in-flight refresh coalescing on explicit writes, slot switches, or revoked auth.
    func invalidateReadRefresh(for titleID: String) {
        let upper = titleID.uppercased()
        refreshGenerationByTitle[upper] = (refreshGenerationByTitle[upper] ?? 0) &+ 1
        inFlightReadRefreshByTitle.removeValue(forKey: upper)
        pendingFollowUpRefreshByTitle.removeValue(forKey: upper)
    }

    /// R3-04: Registers currently visible titles when the saves UI opens/closes to scope passive beacon refreshes.
    package func registerActiveVisibleTitle(_ titleID: String) {
        let upper = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return }
        activeVisibleTitleIDs.insert(upper)
    }

    package func unregisterActiveVisibleTitle(_ titleID: String) {
        let upper = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return }
        activeVisibleTitleIDs.remove(upper)
    }

    /// Refreshes device online state and `lastSeen` after any authenticated TCP exchange,
    /// preventing the 11s beacon TTL from falsely marking an active Switch offline.
    func recordAuthenticatedReachability(
        deviceID: String,
        host: String,
        runningTitle: String? = nil,
        generation: UInt64? = nil,
        paused: Bool? = nil
    ) {
        let lower = deviceID.lowercased()
        let ts = now()
        lastSeenAtByID[lower] = ts
        if var existing = onlineByID[lower] {
            if !host.isEmpty { existing.host = host }
            if let runningTitle { existing.runningTitle = runningTitle }
            if let generation { existing.generation = generation }
            if let paused { existing.paused = paused }
            existing.discoveredAt = ts
            onlineByID[lower] = existing
        } else if let dev = devices.first(where: { $0.deviceID.lowercased() == lower }) {
            let effectiveHost = host.isEmpty ? (dev.lastHost ?? "") : host
            guard !effectiveHost.isEmpty else { return }
            onlineByID[lower] = DiscoveredSwitch(
                deviceID: dev.deviceID,
                deviceName: dev.deviceName,
                model: dev.model,
                host: effectiveHost,
                tcpPort: dev.lastPort,
                runningTitle: runningTitle ?? "",
                generation: generation ?? dev.lastGeneration,
                paused: paused ?? false,
                discoveredAt: ts
            )
        }
    }

    package func isBusy(deviceID: String, titleID: String? = nil) -> Bool {
        if let titleID {
            return busyKeys.contains("\(deviceID.lowercased()):\(titleID.uppercased())")
        }
        return busyKeys.contains(where: { $0.hasPrefix(deviceID.lowercased() + ":") })
    }

    package func statuses(for titleID: String) -> [SwitchGameDeviceStatus] {
        titleStatuses[titleID.uppercased()] ?? []
    }

    /// Loads placeholder state from isolated local cache before initial async refresh returns (`isFromOfflineCache: true, isFreshQuery: false`).
    package func cachedRowsIfUnloaded(
        for titleID: String,
        slot: Int = 1,
        includeDevice: Bool = true,
        cloudFile: URL? = nil,
        cloudState: SwitchCloudState = .disabled
    ) -> [SwitchGameDeviceStatus] {
        let upper = titleID.uppercased()
        if let loaded = titleStatuses[upper], !loaded.isEmpty {
            return loaded
        }
        let reg = ensureRegistry()
        return devices.map { dev in
            let lowerID = dev.deviceID.lowercased()
            let online = onlineByID[lowerID]
            let authMsg = authFailureMessageByID[lowerID]
            let authReason = authFailureReasonByID[lowerID]
            let scope = SwitchSyncScope(
                deviceID: dev.deviceID,
                titleID: upper,
                userUID: dev.preferredUserUID ?? "",
                slot: slot,
                includeDevice: includeDevice,
                cloudFileURL: cloudFile
            )
            let meta = reg?.loadRelayMetadata(scope: scope)
            let switchHash = meta?.lastSwitchHash
            let compareHash = cloudState.isCloudEnabled ? cloudState.canonicalHash : nil
            let baseHash = cloudState.isCloudEnabled ? meta?.lastSyncedHash : meta?.lastLocalSyncedHash
            let consistency = SwitchSyncBridge.classifyConsistency(
                localOrCloudHash: compareHash,
                baseHash: baseHash,
                switchHash: switchHash
            )
            return SwitchGameDeviceStatus(
                deviceID: dev.deviceID,
                deviceName: dev.displayName(discoveredName: online?.deviceName),
                model: online?.model ?? dev.model,
                host: online?.host ?? dev.lastHost,
                port: online?.tcpPort ?? dev.lastPort,
                isOnline: online != nil,
                isGameBusy: !(online?.runningTitle.isEmpty ?? true),
                isPaused: online?.paused ?? false,
                runningTitle: online?.runningTitle ?? "",
                switchHash: switchHash,
                cloudHash: cloudState.rawHash,
                cloudCanonicalHash: cloudState.canonicalHash,
                cloudState: cloudState,
                cloudSaved: cloudState.savedDate,
                switchSaved: meta?.switchSaved,
                switchBytes: meta?.bytes ?? 0,
                switchFiles: meta?.files ?? 0,
                consistency: consistency,
                lastSyncDate: meta?.lastSyncDate,
                isFromOfflineCache: true,
                isFreshQuery: false,
                hasBase: !(baseHash ?? "").isEmpty,
                resolvedUID: dev.preferredUserUID,
                authFailed: authMsg != nil,
                authFailureReason: authReason,
                errorMessage: authMsg
            )
        }
    }

    package func localArtifactsAvailable() -> (nsp: URL, toolbox: URL, ovl: URL?)? {
        return SwitchDeployer.locateLocalArtifacts(repoPath: repoPathProvider())
    }

    // MARK: - Device registration and discovery

    /// CODE-12: Returns `false` when `ensureRegistry() == nil` instead of pretending writes succeeded.
    @discardableResult
    package func addOrUpdateDevice(
        deviceID: String,
        deviceName: String,
        model: String = "Switch",
        linkKeyHex: String,
        host: String?,
        port: UInt16 = NXSyncConstants.defaultTCPPort
    ) -> Bool {
        let cleanID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanKey = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanID.count == 16, DMSyncArchive.isLowerHexString(cleanID),
              LinkKey(hex: cleanKey) != nil else {
            return false
        }
        guard let reg = ensureRegistry() else {
            return false
        }
        let existing = reg.device(id: cleanID)
        let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = SwitchDeviceRecord(
            deviceID: cleanID,
            deviceName: trimmedName.isEmpty ? (existing?.deviceName ?? "Switch") : trimmedName,
            model: model.isEmpty ? (existing?.model ?? "Switch") : model,
            linkKeyHex: cleanKey,
            lastHost: (trimmedHost?.isEmpty == false) ? trimmedHost : existing?.lastHost,
            lastPort: port,
            lastSeen: existing?.lastSeen,
            lastGeneration: existing?.lastGeneration ?? 0,
            preferredUserUID: existing?.preferredUserUID,
            preferredUserName: existing?.preferredUserName
        )
        do {
            try reg.upsertDevice(record)
            devices = reg.allDevices()
            // Bump device auth generation after updating the key so the next authenticated query refreshes auth state.
            if existing?.linkKeyHex.lowercased() != cleanKey {
                authGenerationByDevice[cleanID] = (authGenerationByDevice[cleanID] ?? 0) &+ 1
                authFailureMessageByID.removeValue(forKey: cleanID)
                authFailureReasonByID.removeValue(forKey: cleanID)
            }
            reconfigureCloudWatchers()
            _ = syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false)
            return true
        } catch {
            return false
        }
    }

    /// CODE-12: Blocks deleting a device while deploying, updating, or syncing its key.
    @discardableResult
    package func removeDevice(id: String, purgeRelay: Bool = false) -> Bool {
        let lower = id.lowercased()
        if deployingDeviceID?.lowercased() == lower || (deploying && deployingDeviceID == nil) {
            return false
        }
        guard let reg = ensureRegistry() else { return false }
        do { try reg.removeDevice(id: id, purgeRelayData: purgeRelay) } catch { return false }
        devices = reg.allDevices()
        clearLocalRuntimeState(forRemovedDeviceID: lower)
        reconfigureCloudWatchers()
        _ = syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false)
        return true
    }

    /// Clears local runtime state, cache, and pending tasks for a removed device without touching others.
    func clearLocalRuntimeState(forRemovedDeviceID lower: String) {
        onlineByID.removeValue(forKey: lower)
        lastSeenAtByID.removeValue(forKey: lower)
        lastRunningTitleByID.removeValue(forKey: lower)
        lastPlayedByID.removeValue(forKey: lower)
        authGenerationByDevice.removeValue(forKey: lower)
        authFailureMessageByID.removeValue(forKey: lower)
        authFailureReasonByID.removeValue(forKey: lower)
        pendingAutoRelayIntentsByDevice.removeValue(forKey: lower)
        pendingAutoPushTitlesByDevice.removeValue(forKey: lower)
        for key in Array(pendingMacBusyByKey.keys) where key.hasPrefix(lower + ":") {
            pendingMacBusyByKey.removeValue(forKey: key)
        }
        cancelPendingAutoSyncs(forDeviceID: lower, preserveBidirectional: false)
        for (key, task) in activeAutoSyncTasks where key.hasPrefix(lower + ":") { task.cancel() }
        for key in Array(autoSyncTransientRetryCountByKey.keys) where key.hasPrefix(lower + ":") {
            autoSyncTransientRetryCountByKey.removeValue(forKey: key)
        }
        for key in Array(processedCloudHashByTarget.keys) where key.deviceID == lower {
            processedCloudHashByTarget.removeValue(forKey: key)
        }
        for key in titleStatuses.keys {
            titleStatuses[key]?.removeAll { $0.deviceID.caseInsensitiveCompare(lower) == .orderedSame }
        }
    }

    /// M-2: Currently online unpaired Switches on LAN/hotspot (matches iOS `onlineByID.values`, expires on TTL, includes previously deleted online hosts).
    package var nearbyDiscoveredSwitches: [DiscoveredSwitch] {
        let pairedIDs = Set(devices.map { $0.deviceID.lowercased() })
        return onlineByID.values
            .filter { !pairedIDs.contains($0.deviceID.lowercased()) }
            .sorted { $0.deviceID < $1.deviceID }
    }

    /// B-1: Prefers the latest beacon IP/port while polling pairing so network switches stop hitting stale addresses.
    package func currentEndpoint(for deviceID: String, fallback: DiscoveredSwitch) -> (host: String, port: UInt16) {
        if let live = onlineByID[deviceID.lowercased()], !live.host.isEmpty {
            return (live.host, live.tcpPort)
        }
        return (fallback.host, fallback.tcpPort)
    }

    @discardableResult
    package func renameDevice(id: String, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let reg = ensureRegistry() else { return false }
        do {
            _ = try reg.renameDevice(id: id, to: trimmed, now: now())
            devices = reg.allDevices()
            let lower = id.lowercased()
            for tid in Array(titleStatuses.keys) {
                if var rows = titleStatuses[tid] {
                    for idx in rows.indices where rows[idx].deviceID.lowercased() == lower {
                        rows[idx].deviceName = trimmed
                    }
                    titleStatuses[tid] = rows
                }
            }
            _ = syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false)
            return true
        } catch {
            return false
        }
    }

    // MARK: - WarpPoint v2 encrypted mutual pairing confirmation (X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF, no plaintext fallback)

    package enum PairingRequestOutcome: Sendable {
        case pending(session: PairingSessionState, expiresInSec: UInt64)
        case busy
        case failed(Error)
    }

    package func requestPairing(
        for target: DiscoveredSwitch,
        clientName: String = Host.current().localizedName ?? "Mac",
        requestID: String = SwitchSyncClient.generatePairingRequestID()
    ) async -> PairingRequestOutcome {
        let transport = self.transport
        let handshake = PairingClientHandshake(
            clientName: clientName,
            clientPlatform: "macOS",
            requestID: requestID
        )
        let endpoint = currentEndpoint(for: target.deviceID, fallback: target)
        let expectedID = target.deviceID
        return await Task.detached(priority: .userInitiated) {
            do {
                let resp = try transport.requestPairing(
                    host: endpoint.host,
                    port: endpoint.port,
                    clientName: handshake.clientName,
                    clientPlatform: handshake.clientPlatform,
                    requestID: handshake.requestID,
                    clientPubkeyHex: handshake.clientPublicKeyHex
                )
                if resp.status == "busy" { return .busy }
                let session = try handshake.finalize(with: resp, expectedDeviceID: expectedID)
                let ttl = min(max(resp.expiresInSec ?? 90, 5), 95)
                return .pending(session: session, expiresInSec: ttl)
            } catch {
                return .failed(error)
            }
        }.value
    }

    package func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) async -> Result<PairStatusResponse, Error> {
        let transport = self.transport
        return await Task.detached(priority: .userInitiated) {
            Result {
                try transport.pollPairingStatus(host: host, port: port, requestID: requestID)
            }
        }.value
    }

    package func cancelPairing(host: String, port: UInt16, requestID: String) {
        let transport = self.transport
        Task.detached(priority: .utility) {
            _ = try? transport.cancelPairing(host: host, port: port, requestID: requestID)
        }
    }

    @discardableResult
    package func completePairing(
        response: PairStatusResponse,
        session: PairingSessionState,
        discovered: DiscoveredSwitch
    ) -> Result<SwitchDeviceRecord, Error> {
        let creds: VerifiedPairingCredentials
        do {
            creds = try PairingCrypto.decryptApprovedCredentials(response: response, session: session)
        } catch {
            return .failure(error)
        }
        guard creds.deviceID.caseInsensitiveCompare(discovered.deviceID) == .orderedSame else {
            return .failure(SwitchSyncError.unauthorized("Connected Switch device_id mismatch."))
        }
        let endpoint = currentEndpoint(for: discovered.deviceID, fallback: discovered)
        let name = creds.deviceName.isEmpty ? discovered.deviceName : creds.deviceName
        let model = creds.model.isEmpty ? discovered.model : creds.model
        let port = creds.tcpPort != 0 ? creds.tcpPort : endpoint.port
        let ok = addOrUpdateDevice(
            deviceID: creds.deviceID,
            deviceName: name,
            model: model,
            linkKeyHex: creds.linkKeyHex,
            host: endpoint.host,
            port: port
        )
        guard ok, let saved = devices.first(where: { $0.deviceID.caseInsensitiveCompare(creds.deviceID) == .orderedSame }) else {
            return .failure(SwitchBridgeFailure.ioFailed(localizer.t("switchSync.registerFailedShort")))
        }
        recordSuccessToast(
            text: String(format: localizer.t("switchSync.pairSucceeded"), name),
            symbol: "checkmark.circle.fill"
        )
        refreshTrackedTitlesAfterPairing()
        return .success(saved)
    }

    private func refreshTrackedTitlesAfterPairing() {
        for titleID in activeVisibleTitleIDs {
            guard let ctx = autoSyncContextProvider?(titleID) else { continue }
            let cloudFile = ctx.cloudFolder.map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: titleID, slot: ctx.slot) }
            _ = refreshTitle(titleID, localSave: ctx.localSave, cloudFile: cloudFile, slot: ctx.slot, includeDevice: ctx.includeDevice)
        }
    }

    package func recordSuccessToast(titleID: String = "", text: String, symbol: String = "checkmark.circle.fill") {
        lastSuccessToast = SwitchSuccessToast(titleID: titleID, text: text, symbol: symbol)
    }

    /// Records a sync-success notice in the title status table and triggers the app-level toast HUD.
    func recordSyncSuccessMessage(titleID: String, text: String) {
        let upper = titleID.uppercased()
        lastSyncMessageByTitle[upper] = (text, true)
        lastSuccessToast = SwitchSuccessToast(titleID: upper, text: text, symbol: "checkmark.circle.fill")
    }

    package func clearSyncMessage(for titleID: String) {
        lastSyncMessageByTitle.removeValue(forKey: titleID.uppercased())
    }

    @discardableResult
    package func discoverNow(timeout: TimeInterval = 1.5) -> Task<Void, Never> {
        discoverGeneration &+= 1
        let gen = discoverGeneration
        discovering = true
        let knownHosts = devices.compactMap(\.lastHost)
        let transport = self.transport
        return Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                transport.discover(knownHosts: knownHosts, timeout: timeout)
            }.value
            guard let self, self.discoverGeneration == gen else { return }
            self.discovering = false
            for item in found {
                self.handleIncomingBeacon(item, at: item.discoveredAt)
            }
        }
    }

    /// CODE-09: Records a device-level auth failure, bumps auth generation, and marks all loaded rows for that device unwritable.
    func recordDeviceAuthFailure(deviceID lowerID: String, message: String, reason: SwitchAuthFailureReason) {
        authGenerationByDevice[lowerID] = (authGenerationByDevice[lowerID] ?? 0) &+ 1
        authFailureMessageByID[lowerID] = message
        authFailureReasonByID[lowerID] = reason
        for tid in Array(titleStatuses.keys) {
            guard var rows = titleStatuses[tid] else { continue }
            var changed = false
            for idx in rows.indices where rows[idx].deviceID.lowercased() == lowerID {
                rows[idx].authFailed = true
                rows[idx].authFailureReason = reason
                rows[idx].errorMessage = message
                rows[idx].isFreshQuery = false
                rows[idx].isFromOfflineCache = true
                changed = true
            }
            if changed {
                titleStatuses[tid] = rows
            }
        }
    }

    /// CODE-05: Acquires per-path in-process serialization so concurrent devices targeting the same save are not dropped.
    func acquireResourceLocks(keys: [String]) async {
        let ordered = Array(Set(keys)).sorted()
        for key in ordered {
            while activeResourceLocks.contains(key) {
                await withCheckedContinuation { cont in
                    resourceWaiters[key, default: []].append(cont)
                }
            }
            activeResourceLocks.insert(key)
        }
    }

    func releaseResourceLocks(keys: [String]) {
        let ordered = Array(Set(keys)).sorted().reversed()
        for key in ordered {
            activeResourceLocks.remove(key)
            if var waiters = resourceWaiters[key], !waiters.isEmpty {
                let next = waiters.removeFirst()
                if waiters.isEmpty {
                    resourceWaiters.removeValue(forKey: key)
                } else {
                    resourceWaiters[key] = waiters
                }
                next.resume()
            }
        }
    }

    func ensureRegistry() -> SwitchDeviceRegistry? {
        guard !simulateUnavailableRegistry else {
            self.registry = nil
            return nil
        }
        if let registry { return registry }
        let reg = try? SwitchDeviceRegistry(rootDirectory: rootDirectory)
        self.registry = reg
        return reg
    }

    func describeError(_ error: Error) -> String {
        Self.formatError(error, localizer: localizer)
    }
}
