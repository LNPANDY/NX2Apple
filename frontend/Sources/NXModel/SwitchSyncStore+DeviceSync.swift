import Foundation
import os
import SwitchSaveSync

/// Automatic bidirectional iCloud sync of paired Switch devices and keys on Mac (via `nxsync-devices.json`).
@MainActor
extension SwitchSyncStore {
    func resolvedDeviceSyncCloudFolders() -> [URL] {
        var seen: Set<URL> = []
        return (cloudFolderProvider?() ?? []).map(\.standardizedFileURL).filter { seen.insert($0).inserted }
    }

    nonisolated func registryForSaveOperations(at root: URL) throws -> SwitchDeviceRegistry {
        try SwitchDeviceRegistry(rootDirectory: root) { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncPairedDevicesWithCloudIfConfigured(triggerDiscoveryOnImport: false)
            }
        }
    }

    /// Runs a serialized bidirectional device manifest merge with the current global iCloud saves root.
    /// - Note: Coalesces a follow-up pass if a sync is already in flight.
    @discardableResult
    package func syncPairedDevicesWithCloudIfConfigured(
        triggerDiscoveryOnImport: Bool = true
    ) -> Task<[SwitchDeviceCloudSyncResult], Never> {
        deviceManifestRetry.reset()
        return runDeviceManifestSync(triggerDiscoveryOnImport: triggerDiscoveryOnImport)
    }

    private func runDeviceManifestSync(triggerDiscoveryOnImport: Bool) -> Task<[SwitchDeviceCloudSyncResult], Never> {
        let cloudFolders = resolvedDeviceSyncCloudFolders()
        deviceManifestRetry.updateFolders(cloudFolders)
        if let active = activeDeviceManifestSyncTask {
            deviceManifestSyncPendingFollowUp = true
            deviceManifestSyncFollowUpTriggerDiscovery = deviceManifestSyncFollowUpTriggerDiscovery || triggerDiscoveryOnImport
            return active
        }
        guard !simulateUnavailableRegistry, !cloudFolders.isEmpty else { return Task { [] } }

        let rootDir = rootDirectory
        let nowProvider = self.now
        let watcherGeneration = cloudWatcher.currentGeneration
        let task = Task<[SwitchDeviceCloudSyncResult], Never> { @MainActor [weak self] in
            guard let self else { return [] }
            let previousDevicesByID = Dictionary(
                uniqueKeysWithValues: self.devices.map { ($0.deviceID.lowercased(), $0) }
            )
            let results: [SwitchDeviceCloudSyncResult] = await Task.detached(priority: .utility) {
                guard let reg = try? SwitchDeviceRegistry(rootDirectory: rootDir) else {
                    return []
                }
                return cloudFolders.map { SwitchDeviceManifestSync.syncWithCloudFolder($0, registry: reg, now: nowProvider()) }
            }.value

            self.activeDeviceManifestSyncTask = nil
            guard !Task.isCancelled else { return [] }

            for (folder, result) in zip(cloudFolders, results) {
                self.applyDeviceCloudSyncResult(
                    result,
                    cloudFolder: folder,
                    watcherGeneration: watcherGeneration,
                    previousDevicesByID: previousDevicesByID,
                    triggerDiscoveryOnImport: triggerDiscoveryOnImport
                )
            }

            if self.cloudWatcher.currentGeneration == watcherGeneration,
               self.resolvedDeviceSyncCloudFolders() == cloudFolders {
                let deferred = results.contains { result in
                    if case .deferredPlaceholder = result { return true }
                    return false
                }
                if deferred {
                    self.deviceManifestRetry.schedule { [weak self] in
                        guard let self, self.resolvedDeviceSyncCloudFolders() == cloudFolders else { return }
                        _ = self.runDeviceManifestSync(triggerDiscoveryOnImport: triggerDiscoveryOnImport)
                    }
                } else {
                    self.deviceManifestRetry.reset()
                }
            }

            if self.deviceManifestSyncPendingFollowUp {
                let followUpDiscover = self.deviceManifestSyncFollowUpTriggerDiscovery
                self.deviceManifestSyncPendingFollowUp = false
                self.deviceManifestSyncFollowUpTriggerDiscovery = false
                _ = await self.runDeviceManifestSync(
                    triggerDiscoveryOnImport: followUpDiscover
                ).value
            }
            return results
        }
        activeDeviceManifestSyncTask = task
        return task
    }

    /// Checks device manifests in the background before scheduling a sync from a filesystem event.
    func syncPairedDevicesFromCloudWatcherIfNeeded() {
        let cloudFolders = resolvedDeviceSyncCloudFolders()
        guard !simulateUnavailableRegistry, !cloudFolders.isEmpty else { return }
        let lastObserved = lastObservedCloudManifestsByFolder
        let generation = cloudWatcher.currentGeneration
        Task { @MainActor [weak self] in
            let changed = await Task.detached(priority: .utility) {
                cloudFolders.contains { SwitchDeviceManifestSync.cloudManifestMayHaveChanged(in: $0, lastObserved: lastObserved[$0]) }
            }.value
            guard changed, let self, self.cloudWatcher.currentGeneration == generation else { return }
            _ = self.runDeviceManifestSync(triggerDiscoveryOnImport: true)
        }
    }

    private func applyDeviceCloudSyncResult(
        _ result: SwitchDeviceCloudSyncResult,
        cloudFolder: URL,
        watcherGeneration: UInt64,
        previousDevicesByID: [String: SwitchDeviceRecord],
        triggerDiscoveryOnImport: Bool
    ) {
        let outcome: SwitchDeviceManifestMergeOutcome
        let replacedCloudFile: Bool
        switch result {
        case .synced(let merged, let written, let observed):
            lastObservedCloudManifestsByFolder[cloudFolder] = observed
            replacedCloudFile = written != nil
            outcome = merged
        case .deferredPlaceholder:
            switchSyncLog.info("Deferred Switch device manifest sync: iCloud placeholder still downloading")
            return
        case .corruptRemote:
            switchSyncLog.warning("Skipped corrupt iCloud Switch device manifest to protect local paired devices")
            return
        case .unreadable:
            switchSyncLog.warning("Cloud Switch device manifest unreadable; keeping local paired devices")
            return
        }

        defer {
            if (replacedCloudFile || outcome.localChanged) && cloudWatcher.currentGeneration == watcherGeneration {
                reconfigureCloudWatchers()
            }
        }
        guard outcome.localChanged else { return }

        if let reg = ensureRegistry() {
            devices = reg.allDevices()
        }

        for removed in outcome.removedDeviceIDs {
            clearLocalRuntimeState(forRemovedDeviceID: removed.lowercased())
        }

        if !outcome.removedDeviceIDs.isEmpty {
            let names = outcome.removedDeviceIDs.map { id in
                previousDevicesByID[id.lowercased()]?.deviceName ?? String(id.suffix(4)).uppercased()
            }.joined(separator: "、")
            recordSuccessToast(
                text: String(format: localizer.t("switchSync.removedOnAnotherDevice"), names),
                symbol: "info.circle.fill"
            )
        }

        for dev in devices {
            let lower = dev.deviceID.lowercased()
            if let old = previousDevicesByID[lower],
               old.linkKeyHex.lowercased() != dev.linkKeyHex.lowercased() {
                authGenerationByDevice[lower] = (authGenerationByDevice[lower] ?? 0) &+ 1
                authFailureMessageByID.removeValue(forKey: lower)
                authFailureReasonByID.removeValue(forKey: lower)
            }
        }

        if outcome.credentialOrUserChanged || !outcome.removedDeviceIDs.isEmpty {
            bumpConfigGeneration()
        }

        let addedCount = outcome.addedDeviceIDs.count
        let updatedCount = outcome.updatedDeviceIDs.count
        let removedCount = outcome.removedDeviceIDs.count
        switchSyncLog.info("Synced Switch device manifest via iCloud: added=\(addedCount) updated=\(updatedCount) removed=\(removedCount)")

        if triggerDiscoveryOnImport, !outcome.addedDeviceIDs.isEmpty {
            _ = discoverNow(timeout: 1.0)
        }
    }
}
