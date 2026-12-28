import Foundation
import SwitchSaveSync

/// Abstract Switch sync session interface so unit tests can inject loopback or in-memory stubs.
package protocol SwitchSyncClientTransport: Sendable {
    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch]
    func resolveUserUID(
        device: SwitchDeviceRecord,
        host: String,
        registry: SwitchDeviceRegistry?
    ) throws -> String
    func queryTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool
    ) throws -> (response: QuerySavesResponse, item: SaveStatusItem)
    /// Resolves the pinned user UID and queries save status in a single TCP session to avoid colliding back-to-back connections.
    func queryTitleResolvingUID(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem)
    func pullTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        to destinationURL: URL
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone)
    func pullTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        purpose: String?,
        to destinationURL: URL
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone)
    func pushTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        archiveURL: URL,
        expectedHash: String,
        includeDevice: Bool
    ) throws -> PushSaveOK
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
        diagLog: SyncDiagnosticLog?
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

extension SwitchSyncClientTransport {
    package func requestPairing(
        host: String,
        port: UInt16,
        clientName: String,
        clientPlatform: String,
        requestID: String,
        clientPubkeyHex: String
    ) throws -> PairRequestResponse {
        throw SwitchSyncError.protocolError("Pairing not supported by this transport.")
    }

    package func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairStatusResponse {
        throw SwitchSyncError.protocolError("Pairing not supported by this transport.")
    }

    package func cancelPairing(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairCancelResponse {
        PairCancelResponse(status: "cancelled")
    }
    package func resolveUserUID(
        device: SwitchDeviceRecord,
        host: String,
        registry: SwitchDeviceRegistry?
    ) throws -> String {
        device.preferredUserUID ?? ""
    }

    package func queryTitleResolvingUID(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem) {
        let uid = try resolveUserUID(device: device, host: host, registry: registry)
        var updated = device
        if !uid.isEmpty { updated.preferredUserUID = uid }
        let queried = try queryTitle(device: updated, host: host, titleID: titleID, includeDevice: includeDevice)
        return (uid, queried.response, queried.item)
    }

    package func pullTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        purpose: String?,
        to destinationURL: URL
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        try pullTitle(
            device: device,
            host: host,
            titleID: titleID,
            includeDevice: includeDevice,
            to: destinationURL
        )
    }

    package func relaySyncWithCloud(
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
        diagLog: SyncDiagnosticLog?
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
            backupHooks: backupHooks
        )
    }

    package func relaySyncWithCloud(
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

/// Default LAN / Personal Hotspot real transport implementation.
package struct LiveSwitchSyncTransport: SwitchSyncClientTransport {
    package init() {}

    package func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] {
        let targets = LanDiscovery.buildProbeTargets(knownHosts: knownHosts, includeHotspotRange: true)
        return LanDiscovery.discover(
            udpPort: NXSyncConstants.defaultUDPPort,
            probeHosts: targets,
            sendBroadcastProbe: true,
            bindListenPort: false,
            timeout: timeout
        )
    }

    /// CR-10: Resolves and pins the active Switch user UID via `GET_INFO` before RPC calls; throws if the pinned account disappeared.
    package func resolveUserUID(
        device: SwitchDeviceRecord,
        host: String,
        registry: SwitchDeviceRegistry?
    ) throws -> String {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchBridgeFailure.missingHostOrKey }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(
                host: host,
                port: device.lastPort,
                linkKey: key,
                clientName: CloudSaveCheck.currentDeviceModel(),
                expectedDeviceID: device.deviceID
            )
            return try SwitchSyncCoordinator.resolvePinnedUserUID(
                explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: registry
            )
        }
    }

    /// Runs `connectAndAuthenticate` -> `resolvePinnedUserUID` -> `querySaves` on one connection serialized by `SwitchDeviceSessionGate`.
    package func queryTitleResolvingUID(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        registry: SwitchDeviceRegistry?
    ) throws -> (resolvedUID: String, response: QuerySavesResponse, item: SaveStatusItem) {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchBridgeFailure.missingHostOrKey }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(
                host: host,
                port: device.lastPort,
                linkKey: key,
                clientName: CloudSaveCheck.currentDeviceModel(),
                expectedDeviceID: device.deviceID
            )
            return try SwitchSyncCoordinator.queryTitle(device: device, titleID: titleID, includeDevice: includeDevice,
                                                        client: client, registry: registry)
        }
    }

    package func queryTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool
    ) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        let res = try queryTitleResolvingUID(
            device: device,
            host: host,
            titleID: titleID,
            includeDevice: includeDevice,
            registry: nil
        )
        return (res.response, res.item)
    }

    package func pullTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        to destinationURL: URL
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        try pullTitle(
            device: device,
            host: host,
            titleID: titleID,
            includeDevice: includeDevice,
            purpose: nil,
            to: destinationURL
        )
    }

    package func pullTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        includeDevice: Bool,
        purpose: String?,
        to destinationURL: URL
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchBridgeFailure.missingHostOrKey }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(
                host: host,
                port: device.lastPort,
                linkKey: key,
                clientName: CloudSaveCheck.currentDeviceModel(),
                expectedDeviceID: device.deviceID
            )
            let resolvedUID = try SwitchSyncCoordinator.resolvePinnedUserUID(explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: nil)
            return try client.pullSave(
                titleID: titleID,
                userUID: resolvedUID,
                includeDevice: includeDevice,
                purpose: purpose,
                to: destinationURL
            )
        }
    }

    package func pushTitle(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        archiveURL: URL,
        expectedHash: String,
        includeDevice: Bool
    ) throws -> PushSaveOK {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchBridgeFailure.missingHostOrKey }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(
                host: host,
                port: device.lastPort,
                linkKey: key,
                clientName: CloudSaveCheck.currentDeviceModel(),
                expectedDeviceID: device.deviceID
            )
            let resolvedUID = try SwitchSyncCoordinator.resolvePinnedUserUID(explicitUID: device.preferredUserUID ?? "", deviceID: device.deviceID, client: client, registry: nil)
            return try client.pushSave(
                archiveURL: archiveURL,
                titleID: titleID,
                userUID: resolvedUID,
                expectedHash: expectedHash,
                includeDevice: includeDevice
            )
        }
    }

    package func relaySyncWithCloud(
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
            diagLog: nil
        )
    }

    package func relaySyncWithCloud(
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
        diagLog: SyncDiagnosticLog?
    ) throws -> SwitchTitleSyncOutcome {
        try SwitchDeviceSessionGate.withLock(deviceID: device.deviceID) {
            guard let key = device.linkKey else { throw SwitchBridgeFailure.missingHostOrKey }
            let client = SwitchSyncClient()
            defer { client.disconnect() }
            _ = try client.connectAndAuthenticate(
                host: host,
                port: device.lastPort,
                linkKey: key,
                clientName: CloudSaveCheck.currentDeviceModel(),
                expectedDeviceID: device.deviceID
            )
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
                shouldAbortBeforeWrite: { Task.isCancelled },
                diagLog: diagLog,
                allowSkippingRoutineWirelessBackup: true
            )
        }
    }

    package func requestPairing(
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

    package func pollPairingStatus(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairStatusResponse {
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        return try client.pollPairingStatus(host: host, port: port, requestID: requestID)
    }

    package func cancelPairing(
        host: String,
        port: UInt16,
        requestID: String
    ) throws -> PairCancelResponse {
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        return try client.cancelPairing(host: host, port: port, requestID: requestID)
    }
}
