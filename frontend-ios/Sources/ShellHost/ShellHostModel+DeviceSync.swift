import Foundation
import os
import ShellUI
import SwitchSaveSync

private let iosSwitchDeviceSyncLog = Logger(subsystem: "org.nxnative.shell", category: "SwitchDeviceSync")

/// Bidirectional sync of paired Switch devices and keys on iOS:
/// - Fallback without iCloud: consumes `Documents/.nxsync-seed.json` pushed by Mac via `devicectl` on launch/foreground.
/// - Automatic iCloud sync: merges `nxsync-devices.json` in bound cloud folders via LWW + tombstone.
@MainActor
extension ShellHostModel {
    nonisolated func registryForSaveOperations(at root: URL) throws -> SwitchDeviceRegistry {
        try SwitchDeviceRegistry(rootDirectory: root) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.syncSwitchDevicesNow(triggerDiscoveryOnImport: false)
            }
        }
    }

    /// Syncs the Mac-pushed seed file and iCloud device manifest (serialized with follow-up coalescing).
    /// - Parameter triggerDiscoveryOnImport: Whether to trigger LAN/hotspot discovery immediately when new devices are imported.
    @discardableResult
    public func syncSwitchDevicesNow(triggerDiscoveryOnImport: Bool = true) async -> Bool {
        switchDeviceManifestRetry.reset()
        return await runSwitchDeviceSync(triggerDiscoveryOnImport: triggerDiscoveryOnImport)
    }

    private func runSwitchDeviceSync(triggerDiscoveryOnImport: Bool) async -> Bool {
        let cloudFolders = resolvedCloudFoldersForDeviceSync()
        switchDeviceManifestRetry.updateFolders(cloudFolders)
        if let active = switchDeviceSyncTask {
            switchDeviceSyncPendingFollowUp = true
            switchDeviceSyncFollowUpTriggerDiscovery = switchDeviceSyncFollowUpTriggerDiscovery || triggerDiscoveryOnImport
            await active.value
            return true
        }

        let rootDir = switchSyncRootDirectory
        let seedURL = SwitchSyncedDeviceManifest.iosSeedURL(in: rootDir)
        let nowDate = config.now()
        let previousByID = Dictionary(
            uniqueKeysWithValues: switchDeviceRecords.map { ($0.deviceID.lowercased(), $0) }
        )

        struct SyncPassResult: Sendable {
            let localChanged: Bool
            let addedDeviceIDs: [String]
            let updatedDeviceIDs: [String]
            let removedDeviceIDs: [String]
            let credentialOrUserChanged: Bool
            let hadDeferredPlaceholder: Bool
            let hadCorruptFile: Bool
        }

        let task = Task<Void, Never> { @MainActor [weak self] in
            let pass: SyncPassResult = await Task.detached(priority: .utility) {
                guard let reg = try? SwitchDeviceRegistry(rootDirectory: rootDir) else {
                    return SyncPassResult(
                        localChanged: false,
                        addedDeviceIDs: [],
                        updatedDeviceIDs: [],
                        removedDeviceIDs: [],
                        credentialOrUserChanged: false,
                        hadDeferredPlaceholder: false,
                        hadCorruptFile: false
                    )
                }

                var localChanged = false
                var added: Set<String> = []
                var updated: Set<String> = []
                var removed: Set<String> = []
                var credOrUserChanged = false
                var deferredPlaceholder = false
                var corrupt = false

                // 1. Consume the seed manifest pushed by Mac during install/update (works without iCloud)
                let seedRes = SwitchDeviceManifestSync.importSeedFile(
                    at: seedURL,
                    into: reg,
                    now: nowDate
                )
                switch seedRes {
                case .imported(let outcome):
                    if outcome.localChanged {
                        localChanged = true
                        added.formUnion(outcome.addedDeviceIDs)
                        updated.formUnion(outcome.updatedDeviceIDs)
                        removed.formUnion(outcome.removedDeviceIDs)
                        credOrUserChanged = credOrUserChanged || outcome.credentialOrUserChanged
                    }
                case .corrupt:
                    corrupt = true
                case .unreadable:
                    iosSwitchDeviceSyncLog.warning("Seed import skipped due to I/O error")
                case .absent:
                    break
                }

                // 2. Merge with bound iCloud save folders via LWW + tombstone
                for folder in cloudFolders {
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    let cloudRes = SwitchDeviceManifestSync.syncWithCloudFolder(
                        folder,
                        registry: reg,
                        now: nowDate
                    )
                    switch cloudRes {
                    case .synced(let outcome, _, _):
                        if outcome.localChanged {
                            localChanged = true
                            added.formUnion(outcome.addedDeviceIDs)
                            updated.formUnion(outcome.updatedDeviceIDs)
                            removed.formUnion(outcome.removedDeviceIDs)
                            credOrUserChanged = credOrUserChanged || outcome.credentialOrUserChanged
                        }
                    case .deferredPlaceholder:
                        deferredPlaceholder = true
                    case .corruptRemote:
                        corrupt = true
                    case .unreadable:
                        iosSwitchDeviceSyncLog.warning("Cloud Switch device manifest sync skipped: folder or file unreadable")
                    }
                }

                return SyncPassResult(
                    localChanged: localChanged,
                    addedDeviceIDs: added.sorted(),
                    updatedDeviceIDs: updated.sorted(),
                    removedDeviceIDs: removed.sorted(),
                    credentialOrUserChanged: credOrUserChanged,
                    hadDeferredPlaceholder: deferredPlaceholder,
                    hadCorruptFile: corrupt
                )
            }.value

            guard let self else { return }
            self.switchDeviceSyncTask = nil

            if self.switchIsInForeground, self.resolvedCloudFoldersForDeviceSync() == cloudFolders {
                if pass.hadDeferredPlaceholder {
                    iosSwitchDeviceSyncLog.info("Deferred iOS Switch device manifest sync: iCloud placeholder still downloading")
                    self.switchDeviceManifestRetry.schedule { [weak self] in
                        guard let self, self.switchIsInForeground,
                              self.resolvedCloudFoldersForDeviceSync() == cloudFolders else { return }
                        _ = await self.runSwitchDeviceSync(triggerDiscoveryOnImport: triggerDiscoveryOnImport)
                    }
                } else {
                    self.switchDeviceManifestRetry.reset()
                }
            }
            if pass.hadCorruptFile {
                iosSwitchDeviceSyncLog.warning("Ignored corrupt Switch device manifest to protect local paired devices")
            }

            if pass.localChanged {
                self.reloadSwitchDevicesFromDisk()
                for removedID in pass.removedDeviceIDs {
                    let lower = removedID.lowercased()
                    self.clearSwitchRuntimeState(lower)
                }
                if !pass.removedDeviceIDs.isEmpty {
                    let names = pass.removedDeviceIDs.map { id in
                        previousByID[id.lowercased()]?.deviceName ?? String(id.suffix(4)).uppercased()
                    }.joined(separator: ", ")
                    self.notice = hostText("Removed \(names) on another device.")
                }
                for rec in self.switchDeviceRecords {
                    let lower = rec.deviceID.lowercased()
                    if let prev = previousByID[lower],
                       prev.linkKeyHex.lowercased() != rec.linkKeyHex.lowercased() {
                        self.switchAuthGenerationByDevice[lower] = (self.switchAuthGenerationByDevice[lower] ?? 0) &+ 1
                        self.switchAuthFailureByDevice.removeValue(forKey: lower)
                    }
                }
                if pass.credentialOrUserChanged || !pass.removedDeviceIDs.isEmpty {
                    self.invalidateSwitchAutoSync()
                }
                self.rebuildSwitchDeviceSummaries()
                self.details = self.entries.map(self.detail(for:))
                iosSwitchDeviceSyncLog.info("Merged Switch device manifest on iOS: added=\(pass.addedDeviceIDs.count) updated=\(pass.updatedDeviceIDs.count) removed=\(pass.removedDeviceIDs.count)")

                if triggerDiscoveryOnImport, !pass.addedDeviceIDs.isEmpty, !self.isBusyWithGame {
                    await self.discoverSwitchesNow(timeout: 0.9)
                }
            }

            if self.switchDeviceSyncPendingFollowUp {
                let followDiscover = self.switchDeviceSyncFollowUpTriggerDiscovery
                self.switchDeviceSyncPendingFollowUp = false
                self.switchDeviceSyncFollowUpTriggerDiscovery = false
                _ = await self.runSwitchDeviceSync(triggerDiscoveryOnImport: followDiscover)
            }
        }
        switchDeviceSyncTask = task
        await task.value
        return true
    }
}
