import Darwin
import Foundation
import ShellUI
import SwitchSaveSync

/// One save archive entry discovered under the global iCloud saves directory.
struct DiscoveredCloudSaveEntry: Equatable, Sendable {
    var titleID: String
    var slot: Int
    var includeDevice: Bool
    var fileURL: URL
}

/// One-way manual "Pull iCloud Saves to Switch" flow (iCloud -> Switch only).
/// Discovers all standard `<TitleID>/save*.dmsync` archives directly from the global iCloud saves folder
/// regardless of whether those games are installed on iPhone, computes the strict intersection with saves
/// that already exist on the target Switch, backs up overwritten Switch saves locally, and pushes via CAS.
@MainActor
extension ShellHostModel {
    private enum CloudPullDeviceTarget {
        case ready(record: SwitchDeviceRecord, host: String, name: String)
        case failed(String)
    }

    /// Discovers standard `<TitleID>/save.dmsync` and `<TitleID>/save_user<N>.dmsync` entries (including evicted placeholders).
    nonisolated static func discoverCloudSaveEntries(
        in cloudFolder: URL,
        fileManager fm: FileManager = .default
    ) -> [DiscoveredCloudSaveEntry] {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cloudFolder.path, isDirectory: &isDir), isDir.boolValue,
              Darwin.access(cloudFolder.path, R_OK | X_OK) == 0,
              let topNames = try? fm.contentsOfDirectory(atPath: cloudFolder.path) else {
            return []
        }

        var entries: [DiscoveredCloudSaveEntry] = []
        var seen: Set<String> = []

        for dirName in topNames.sorted() {
            guard isValidHexTitleID(dirName) else { continue }
            let titleID = dirName.uppercased()
            let titleDir = cloudFolder.appendingPathComponent(dirName, isDirectory: true)
            var subIsDir: ObjCBool = false
            guard fm.fileExists(atPath: titleDir.path, isDirectory: &subIsDir), subIsDir.boolValue,
                  Darwin.access(titleDir.path, R_OK | X_OK) == 0,
                  let childNames = try? fm.contentsOfDirectory(atPath: titleDir.path) else {
                continue
            }

            for childName in childNames.sorted() {
                guard let parsed = parseCloudSaveArchiveSlot(fileName: childName) else { continue }
                let key = "\(titleID)#s\(parsed.slot)"
                guard seen.insert(key).inserted else { continue }
                let fileURL = titleDir.appendingPathComponent(parsed.archiveFileName, isDirectory: false)
                entries.append(
                    DiscoveredCloudSaveEntry(
                        titleID: titleID,
                        slot: parsed.slot,
                        includeDevice: parsed.slot == 1,
                        fileURL: fileURL
                    )
                )
            }
        }

        return entries.sorted {
            if $0.titleID != $1.titleID { return $0.titleID < $1.titleID }
            return $0.slot < $1.slot
        }
    }

    private nonisolated static func isValidHexTitleID(_ raw: String) -> Bool {
        raw.count == 16 && DMSyncArchive.isLowerHexString(raw.lowercased())
    }

    private nonisolated static func parseCloudSaveArchiveSlot(fileName: String) -> (slot: Int, archiveFileName: String)? {
        let canonical: String
        if fileName.hasPrefix(".") && fileName.hasSuffix(".icloud") {
            let start = fileName.index(after: fileName.startIndex)
            let end = fileName.index(fileName.endIndex, offsetBy: -".icloud".count)
            guard start < end else { return nil }
            canonical = String(fileName[start..<end])
        } else {
            canonical = fileName
        }

        if canonical == "save.dmsync" {
            return (1, canonical)
        }
        guard canonical.hasPrefix("save_user"), canonical.hasSuffix(".dmsync") else {
            return nil
        }
        let start = canonical.index(canonical.startIndex, offsetBy: "save_user".count)
        let end = canonical.index(canonical.endIndex, offsetBy: -".dmsync".count)
        let digits = String(canonical[start..<end])
        guard let slot = Int(digits), (2...8).contains(slot) else {
            return nil
        }
        return (slot, "save_user\(slot).dmsync")
    }

    /// Scans the global iCloud saves folder and queries the target Switch for its existing saves.
    /// Does NOT filter by installed games and never uploads Switch saves to iCloud.
    public func previewPullCloudSavesToSwitch(deviceID: String) async -> SwitchCloudPullPreviewResult {
        guard !isBusyWithGame else {
            return .failed(hostText("Close the running game before modifying saves."))
        }
        let cloudFolder: URL
        switch shellCloud.resolve() {
        case .url(let url):
            cloudFolder = url
        case .none:
            return .failed(hostText("Choose an iCloud Drive folder in Settings first."))
        case .stale:
            return .failed(hostText("The iCloud Drive folder could not be reached. Choose it again in Settings."))
        }

        let target: CloudPullDeviceTarget = resolveCloudPullTarget(deviceID: deviceID)
        let rec: SwitchDeviceRecord
        let host: String
        let deviceName: String
        switch target {
        case .ready(let record, let resolvedHost, let name):
            rec = record
            host = resolvedHost
            deviceName = name
        case .failed(let msg):
            return .failed(msg)
        }

        let rootDir = switchSyncRootDirectory
        let transport = config.switchSyncTransport
        let installedNames: [String: String] = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id.uppercased(), $0.title) }
        )
        let preferredSlotByTitle: [String: Int] = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id.uppercased(), effectivePlayerSlot(for: $0.id)) }
        )

        return await Task.detached(priority: .userInitiated) {
            let scoped = cloudFolder.startAccessingSecurityScopedResource()
            defer { if scoped { cloudFolder.stopAccessingSecurityScopedResource() } }

            let allDiscovered = Self.discoverCloudSaveEntries(in: cloudFolder)
            guard !allDiscovered.isEmpty else {
                return .noIntersection(message: hostText("No matching saves were found in iCloud for this Switch."))
            }

            // B-1: Bind each titleID to at most one effective slot so multiple player slots never target the same Switch UID.
            let grouped = Dictionary(grouping: allDiscovered, by: \.titleID)
            let discovered: [DiscoveredCloudSaveEntry] = grouped.keys.sorted().compactMap { tid in
                let candidates = grouped[tid] ?? []
                let preferred = preferredSlotByTitle[tid] ?? 1
                if let exact = candidates.first(where: { $0.slot == preferred }) {
                    return exact
                }
                return candidates.min(by: { $0.slot < $1.slot })
            }

            let reg: SwitchDeviceRegistry
            do {
                reg = try SwitchDeviceRegistry(rootDirectory: rootDir)
            } catch {
                return .failed(Self.formatSwitchCloudPullError(error))
            }

            var effectiveRec = rec
            var resolvedUID = rec.preferredUserUID ?? ""
            var statusByKey: [String: SaveStatusItem] = [:]

            for includeDevice in [true, false] {
                let groupEntries = discovered.filter { $0.includeDevice == includeDevice }
                guard !groupEntries.isEmpty else { continue }
                let uniqueTitleIDs = Array(Set(groupEntries.map(\.titleID))).sorted()
                do {
                    let (uid, response) = try transport.queryTitlesResolvingUID(
                        device: effectiveRec,
                        host: host,
                        titleIDs: uniqueTitleIDs,
                        includeDevice: includeDevice,
                        registry: reg
                    )
                    if response.paused == true {
                        return .failed(hostText("Sync is paused on Switch."))
                    }
                    if !uid.isEmpty {
                        resolvedUID = uid
                        effectiveRec.preferredUserUID = uid
                        try? reg.updatePreferredUserUID(uid, forDeviceID: effectiveRec.deviceID)
                    }
                    for item in response.items {
                        let key = "\(item.titleID.uppercased())#\(includeDevice ? "d1" : "d0")"
                        statusByKey[key] = item
                    }
                } catch {
                    return .failed(Self.formatSwitchCloudPullError(error))
                }
            }

            var pending: [SwitchCloudPullCandidate] = []
            var upToDateCount = 0
            var skippedBusyTitles: [String] = []
            var skippedBusySet: Set<String> = []
            var skippedFailedCount = 0

            for entry in discovered {
                let key = "\(entry.titleID)#\(entry.includeDevice ? "d1" : "d0")"
                guard let item = statusByKey[key] else { continue }
                if item.busy {
                    if skippedBusySet.insert(entry.titleID).inserted {
                        skippedBusyTitles.append(entry.titleID)
                    }
                    continue
                }
                if !item.error.isEmpty {
                    skippedFailedCount += 1
                    continue
                }
                // Strict intersection: skip titles that do not already exist on this Switch.
                guard item.exists, !item.hash.isEmpty else { continue }

                let inspection = DMSyncArchive.inspectCloudArchive(
                    in: cloudFolder,
                    cloudFile: entry.fileURL,
                    expectedTitleID: entry.titleID,
                    downloadTimeout: 4.0
                )
                switch inspection {
                case .absent:
                    continue
                case .placeholder, .unreadable, .corrupt:
                    skippedFailedCount += 1
                    continue
                case .valid(let cloudResult, _):
                    guard let cloudCanonicalHash = cloudResult.canonicalNativeHash ?? cloudResult.snapshot.hash,
                          !cloudCanonicalHash.isEmpty else {
                        skippedFailedCount += 1
                        continue
                    }
                    if cloudCanonicalHash == item.hash {
                        upToDateCount += 1
                    } else {
                        let name = installedNames[entry.titleID].flatMap { $0.isEmpty ? nil : $0 } ?? entry.titleID
                        let switchSavedAt = item.saved > 0 ? Date(timeIntervalSince1970: TimeInterval(item.saved)) : nil
                        pending.append(
                            SwitchCloudPullCandidate(
                                titleID: entry.titleID,
                                slot: entry.slot,
                                includeDevice: entry.includeDevice,
                                cloudFilePath: entry.fileURL.standardizedFileURL.path,
                                expectedCloudHash: cloudCanonicalHash,
                                expectedSwitchHash: item.hash,
                                displayName: name,
                                cloudBytes: cloudResult.bytes,
                                cloudSavedAt: cloudResult.snapshot.saved,
                                switchSavedAt: switchSavedAt
                            )
                        )
                    }
                }
            }

            if pending.isEmpty {
                if upToDateCount > 0 || !skippedBusyTitles.isEmpty || skippedFailedCount > 0 {
                    let message = Self.formatNoPendingSummary(
                        upToDateCount: upToDateCount,
                        skippedBusyCount: skippedBusyTitles.count,
                        skippedFailedCount: skippedFailedCount,
                        deviceName: deviceName
                    )
                    if upToDateCount == 0 && skippedBusyTitles.isEmpty && skippedFailedCount > 0 {
                        return .failed(message)
                    }
                    return .upToDate(message: message)
                }
                return .noIntersection(message: hostText("No matching saves were found in iCloud for this Switch."))
            }

            return .readyToConfirm(
                SwitchCloudPullPlan(
                    deviceID: effectiveRec.deviceID,
                    deviceName: deviceName,
                    resolvedUID: resolvedUID,
                    pending: pending,
                    upToDateCount: upToDateCount,
                    skippedBusyTitles: skippedBusyTitles,
                    skippedFailedCount: skippedFailedCount
                )
            )
        }.value
    }

    /// Executes a confirmed one-way iCloud -> Switch pull plan.
    /// For every differing title: backs up the Switch save locally first, pushes the iCloud archive via CAS,
    /// isolates per-title busy/failure errors, and updates local Switch sync metadata (`lastSyncedHash`).
    public func executePullCloudSavesToSwitch(
        plan: SwitchCloudPullPlan,
        onProgress: @MainActor @Sendable (Int, Int, String) -> Void = { _, _, _ in }
    ) async -> SwitchCloudPullExecutionResult {
        guard !isBusyWithGame else {
            let msg = hostText("Close the running game before modifying saves.")
            return SwitchCloudPullExecutionResult(
                updatedTitles: [],
                alreadyUpToDateCount: plan.upToDateCount,
                skippedBusyTitles: plan.skippedBusyTitles,
                failedItems: [],
                summaryMessage: msg
            )
        }

        let cloudFolder: URL
        switch shellCloud.resolve() {
        case .url(let url):
            cloudFolder = url
        case .none:
            let msg = hostText("Choose an iCloud Drive folder in Settings first.")
            return SwitchCloudPullExecutionResult(
                updatedTitles: [],
                alreadyUpToDateCount: plan.upToDateCount,
                skippedBusyTitles: plan.skippedBusyTitles,
                failedItems: [],
                summaryMessage: msg
            )
        case .stale:
            let msg = hostText("The iCloud Drive folder could not be reached. Choose it again in Settings.")
            return SwitchCloudPullExecutionResult(
                updatedTitles: [],
                alreadyUpToDateCount: plan.upToDateCount,
                skippedBusyTitles: plan.skippedBusyTitles,
                failedItems: [],
                summaryMessage: msg
            )
        }

        let target = resolveCloudPullTarget(deviceID: plan.deviceID)
        let rec: SwitchDeviceRecord
        let host: String
        let deviceName: String
        switch target {
        case .ready(let record, let resolvedHost, let name):
            rec = record
            host = resolvedHost
            deviceName = name
        case .failed(let msg):
            return SwitchCloudPullExecutionResult(
                updatedTitles: [],
                alreadyUpToDateCount: plan.upToDateCount,
                skippedBusyTitles: plan.skippedBusyTitles,
                failedItems: [],
                summaryMessage: msg
            )
        }

        let rootDir = switchSyncRootDirectory
        let appDataRoot = config.appDataRoot
        let transport = config.switchSyncTransport
        let now = config.now()

        var updatedTitles: [String] = []
        var alreadyUpToDateCount = plan.upToDateCount
        var skippedBusyTitles = plan.skippedBusyTitles
        var skippedBusySet = Set(plan.skippedBusyTitles)
        var failedItems: [SwitchCloudPullFailure] = []
        var processedTitles: Set<String> = []
        let total = plan.pending.count

        for (index, candidate) in plan.pending.enumerated() {
            onProgress(index + 1, total, candidate.displayName)
            guard processedTitles.insert(candidate.titleID).inserted else {
                failedItems.append(SwitchCloudPullFailure(
                    titleID: candidate.titleID,
                    slot: candidate.slot,
                    reason: hostText("Another save operation is already in progress.")
                ))
                continue
            }
            let gameFolder = appDataRoot.appendingPathComponent(candidate.titleID, isDirectory: true)
            let saveURL = CloudSaveSyncCheck.saveURL(in: gameFolder, slot: candidate.slot)
            guard let pathLock = acquireSavePathLock(for: saveURL) else {
                failedItems.append(SwitchCloudPullFailure(
                    titleID: candidate.titleID,
                    slot: candidate.slot,
                    reason: hostText("Another save operation is already in progress.")
                ))
                continue
            }
            defer { releaseSavePathLock(pathLock) }

            let opKey = "\(rec.deviceID.lowercased()):\(candidate.titleID)"
            guard switchBusyKeys.insert(opKey).inserted else {
                failedItems.append(SwitchCloudPullFailure(
                    titleID: candidate.titleID,
                    slot: candidate.slot,
                    reason: hostText("Another save operation is already in progress.")
                ))
                continue
            }
            defer { switchBusyKeys.remove(opKey) }
            switchRefreshGenerationByGame[candidate.titleID] = (switchRefreshGenerationByGame[candidate.titleID] ?? 0) &+ 1

            let outcome: SinglePullOutcome = await Task.detached(priority: .userInitiated) {
                let scoped = cloudFolder.startAccessingSecurityScopedResource()
                defer { if scoped { cloudFolder.stopAccessingSecurityScopedResource() } }
                return Self.executeSingleCloudPull(
                    candidate: candidate,
                    device: rec,
                    host: host,
                    expectedUID: plan.resolvedUID,
                    cloudFolder: cloudFolder,
                    rootDir: rootDir,
                    gameFolder: gameFolder,
                    transport: transport,
                    now: now
                )
            }.value

            switch outcome {
            case .updated:
                updatedTitles.append(candidate.titleID)
            case .alreadyUpToDate:
                alreadyUpToDateCount += 1
            case .skippedBusy:
                if skippedBusySet.insert(candidate.titleID).inserted {
                    skippedBusyTitles.append(candidate.titleID)
                }
            case .failed(let reason):
                failedItems.append(SwitchCloudPullFailure(
                    titleID: candidate.titleID,
                    slot: candidate.slot,
                    reason: reason
                ))
            }
        }

        if !updatedTitles.isEmpty {
            startBackupScan()
            await awaitBackupScan()
        }

        let summary = Self.formatExecutionSummary(
            updatedCount: updatedTitles.count,
            upToDateCount: alreadyUpToDateCount,
            skippedBusyCount: skippedBusyTitles.count,
            failedCount: failedItems.count + plan.skippedFailedCount,
            deviceName: deviceName
        )
        return SwitchCloudPullExecutionResult(
            updatedTitles: updatedTitles,
            alreadyUpToDateCount: alreadyUpToDateCount,
            skippedBusyTitles: skippedBusyTitles,
            failedItems: failedItems,
            summaryMessage: summary
        )
    }

    private enum SinglePullOutcome: Sendable {
        case updated
        case alreadyUpToDate
        case skippedBusy
        case failed(String)
    }

    private nonisolated static func executeSingleCloudPull(
        candidate: SwitchCloudPullCandidate,
        device: SwitchDeviceRecord,
        host: String,
        expectedUID: String,
        cloudFolder: URL,
        rootDir: URL,
        gameFolder: URL,
        transport: any ShellSwitchSyncTransport,
        now: Date
    ) -> SinglePullOutcome {
        do {
            let reg = try SwitchDeviceRegistry(rootDirectory: rootDir)
            let (resolvedUID, response, item) = try transport.queryTitleResolvingUID(
                device: device,
                host: host,
                titleID: candidate.titleID,
                includeDevice: candidate.includeDevice,
                registry: reg
            )
            if response.paused == true {
                return .failed(hostText("Sync is paused on Switch."))
            }
            if !expectedUID.isEmpty, !resolvedUID.isEmpty,
               resolvedUID.caseInsensitiveCompare(expectedUID) != .orderedSame {
                return .failed(hostText("Save state changed after confirmation. Refresh and try again."))
            }
            if item.busy {
                return .skippedBusy
            }
            if !item.error.isEmpty {
                return .failed(item.error)
            }
            guard item.exists, !item.hash.isEmpty else {
                return .failed(hostText("No save was found on Switch for this game."))
            }

            var effectiveRec = device
            if !resolvedUID.isEmpty {
                effectiveRec.preferredUserUID = resolvedUID
                try? reg.updatePreferredUserUID(resolvedUID, forDeviceID: device.deviceID)
            }

            let cloudFile = URL(fileURLWithPath: candidate.cloudFilePath)
            let inspection = DMSyncArchive.inspectCloudArchive(
                in: cloudFolder,
                cloudFile: cloudFile,
                expectedTitleID: candidate.titleID,
                downloadTimeout: 4.0
            )
            guard case .valid(let cloudResult, _) = inspection,
                  let cloudCanonicalHash = cloudResult.canonicalNativeHash ?? cloudResult.snapshot.hash,
                  !cloudCanonicalHash.isEmpty else {
                return .failed(hostText("The save archive failed integrity verification."))
            }
            guard cloudCanonicalHash == candidate.expectedCloudHash else {
                return .failed(hostText("Save state changed after confirmation. Refresh and try again."))
            }

            let scope = SwitchSyncScope(
                deviceID: effectiveRec.deviceID,
                titleID: candidate.titleID,
                userUID: effectiveRec.preferredUserUID ?? "",
                slot: candidate.slot,
                includeDevice: candidate.includeDevice,
                cloudFileURL: cloudFile
            )
            if item.hash == cloudCanonicalHash {
                _ = try? reg.updateRelayMetadata(scope: scope) { meta in
                    meta.lastSyncedHash = item.hash
                    meta.lastSwitchHash = item.hash
                    meta.lastCloudHash = cloudResult.snapshot.hash
                }
                return .alreadyUpToDate
            }
            guard item.hash == candidate.expectedSwitchHash else {
                return .failed(hostText("Save state changed after confirmation. Refresh and try again."))
            }

            let relayURL = reg.relayArchiveURL(scope: scope)
            let fm = FileManager.default
            try fm.createDirectory(at: relayURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let stagedArchive = URL(fileURLWithPath: relayURL.path + ".cloudpull-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: stagedArchive) }
            try fm.copyItem(at: cloudFile, to: stagedArchive)
            guard let stagedVerified = DMSyncArchive.readArchive(at: stagedArchive, into: nil),
                  let stagedCanonical = stagedVerified.canonicalNativeHash ?? stagedVerified.snapshot.hash,
                  stagedCanonical == candidate.expectedCloudHash else {
                return .failed(hostText("The save archive failed integrity verification."))
            }

            // Always back up the current Switch save locally before overwriting.
            let backupsRoot = CloudSaveSyncCheck.backupsRoot(in: gameFolder, slot: candidate.slot)
            let backup = try PrePushSwitchBackup.acquire(
                expectedSwitchHash: item.hash,
                includeDevice: candidate.includeDevice,
                titleID: candidate.titleID,
                backupsRoot: backupsRoot,
                cloudFile: nil,
                relayArchive: relayURL,
                pullBackup: { dest in
                    let (pulledOld, _) = try transport.pullTitle(
                        device: effectiveRec,
                        host: host,
                        titleID: candidate.titleID,
                        includeDevice: candidate.includeDevice,
                        purpose: "backup",
                        to: dest
                    )
                    return pulledOld.snapshot.hash ?? ""
                },
                backupMeta: SwitchBackupMetadata(
                    side: "switch",
                    deviceID: effectiveRec.deviceID,
                    deviceName: effectiveRec.deviceName,
                    playerSlot: candidate.slot,
                    savedAt: now
                ),
                now: now,
                beforeWrite: nil,
                missPolicy: .pullFromSwitch,
                fileManager: fm
            )

            let ok = try transport.pushTitle(
                device: effectiveRec,
                host: host,
                titleID: candidate.titleID,
                archiveURL: stagedArchive,
                expectedHash: item.hash,
                includeDevice: candidate.includeDevice
            )
            guard ok.hash == stagedCanonical else {
                _ = try? reg.updateRelayMetadata(scope: scope) { meta in
                    meta.lastSwitchHash = ok.hash
                }
                return .failed(hostText("The save archive failed integrity verification."))
            }

            if let backupDir = backup?.backupDirectory {
                SwitchSaveBackup.pruneBackups(
                    in: backupsRoot,
                    side: "switch",
                    keep: SwitchSaveBackup.keepBackups,
                    protectedNames: [backupDir.lastPathComponent]
                )
            }

            // Cache pushed archive locally only; never write anything to iCloud.
            _ = PrePushSwitchBackup.rememberPushedArchive(
                at: stagedArchive,
                relayArchive: relayURL,
                expectedHash: ok.hash,
                titleID: candidate.titleID,
                includeDevice: candidate.includeDevice,
                fileManager: fm
            )

            try reg.updateRelayMetadata(scope: scope) { meta in
                meta.lastSyncedHash = ok.hash
                meta.lastSwitchHash = ok.hash
                meta.lastCloudHash = stagedVerified.snapshot.hash
                meta.lastSyncDate = now
                meta.switchSaved = stagedVerified.snapshot.saved
                meta.files = stagedVerified.files
                meta.bytes = stagedVerified.bytes
                meta.hasDeviceSave = stagedVerified.hasDeviceSave
                meta.hasSizeRecord = stagedVerified.hasSizeRecord
            }
            return .updated
        } catch SwitchSyncError.gameBusy {
            return .skippedBusy
        } catch {
            return .failed(Self.formatSwitchCloudPullError(error))
        }
    }

    private func resolveCloudPullTarget(deviceID: String) -> CloudPullDeviceTarget {
        let lowerID = deviceID.lowercased()
        if let authErr = switchAuthFailureByDevice[lowerID] {
            return .failed(authErr)
        }
        guard let rec = switchDeviceRecords.first(where: { $0.deviceID.lowercased() == lowerID }),
              rec.linkKey != nil else {
            return .failed(hostText("Switch IP address or link key is missing."))
        }
        guard let online = onlineSwitchByID[lowerID] else {
            return .failed(hostText("This Switch is offline. Keep your Switch and iPhone on the same Wi-Fi or Personal Hotspot."))
        }
        if online.paused {
            return .failed(hostText("Sync is paused on Switch."))
        }
        let host = online.host.isEmpty ? (rec.lastHost ?? "") : online.host
        guard !host.isEmpty else {
            return .failed(hostText("Switch IP address or link key is missing."))
        }
        var effectiveRec = rec
        if online.tcpPort != 0 {
            effectiveRec.lastPort = online.tcpPort
        }
        return .ready(
            record: effectiveRec,
            host: host,
            name: rec.displayName(discoveredName: online.deviceName)
        )
    }

    private nonisolated static func formatNoPendingSummary(
        upToDateCount: Int,
        skippedBusyCount: Int,
        skippedFailedCount: Int,
        deviceName: String
    ) -> String {
        if upToDateCount > 0 && skippedBusyCount == 0 && skippedFailedCount == 0 {
            return hostText("All \(upToDateCount) matching saves on \(deviceName) are already up to date.")
        }
        return formatExecutionSummary(
            updatedCount: 0,
            upToDateCount: upToDateCount,
            skippedBusyCount: skippedBusyCount,
            failedCount: skippedFailedCount,
            deviceName: deviceName
        )
    }

    private nonisolated static func formatExecutionSummary(
        updatedCount: Int,
        upToDateCount: Int,
        skippedBusyCount: Int,
        failedCount: Int,
        deviceName: String
    ) -> String {
        var parts: [String] = []
        if updatedCount > 0 {
            parts.append(hostText("\(updatedCount) updated"))
        }
        if upToDateCount > 0 {
            parts.append(hostText("\(upToDateCount) up to date"))
        }
        if skippedBusyCount > 0 {
            parts.append(hostText("\(skippedBusyCount) running"))
        }
        if failedCount > 0 {
            parts.append(hostText("\(failedCount) failed"))
        }
        if parts.isEmpty {
            return hostText("No matching saves were found in iCloud for this Switch.")
        }
        let joined = parts.joined(separator: " · ")
        return hostText("Finished pulling iCloud saves to \(deviceName): \(joined).")
    }

    private nonisolated static func formatSwitchCloudPullError(_ error: Error) -> String {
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
        return hostText("Switch sync failed: \(error.localizedDescription)")
    }
}
