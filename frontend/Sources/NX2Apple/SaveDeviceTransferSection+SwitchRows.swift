import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher
import SwitchSaveSync

/// Nintendo Switch rows in the unified fixed-height device list, the two inline issue banners (auth failure > conflict), and confirmation sheets.
extension SaveDeviceTransferSection {
    var localSaveURL: URL {
        guard let game, let engine else { return model.template.macSave }
        let override = saveSettings.game(game.titleID)
        let eff = SaveLocations.effectiveSave(
            titleID: game.titleID,
            appPath: game.appPath,
            global: saveSettings.global,
            game: override,
            support: support ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
            engine: engine
        )
        return players?.active.saveFolder(base: eff.path, engine: engine) ?? eff.path
    }

    var includeDevice: Bool { players?.active.isDefault ?? true }
    var slot: Int { players?.active.slot ?? 1 }

    var effectiveCloudFolder: URL? {
        guard let game else { return nil }
        let own = GameCloudSaves(titleID: game.titleID, appPath: game.appPath).setting
        let eff = SaveLocations.effectiveCloud(global: saveSettings.global, game: saveSettings.game(game.titleID), own: own)
        guard eff.isOn, let raw = eff.folder,
              let resolved = CloudSaveSync.folder(for: raw, home: home) else {
            return nil
        }
        return URL(fileURLWithPath: resolved, isDirectory: true)
    }

    var cloudConfigInvalidReason: String? {
        guard let game else { return nil }
        let own = GameCloudSaves(titleID: game.titleID, appPath: game.appPath).setting
        let eff = SaveLocations.effectiveCloud(global: saveSettings.global, game: saveSettings.game(game.titleID), own: own)
        if eff.isOn, effectiveCloudFolder == nil {
            return loc.t("saves.macCloudInvalid")
        }
        return nil
    }

    var effectiveCloudFile: URL? {
        guard let game else { return nil }
        return effectiveCloudFolder.map { SwitchDeviceRegistry.cloudArchiveURL(in: $0, titleID: game.titleID, slot: slot) }
    }

    func switchDeviceRow(_ row: SwitchGameDeviceStatus, latestReference: LatestSaveReference? = nil) -> some View {
        let titleID = game?.titleID ?? ""
        let rowBusy = switchSync?.isBusy(deviceID: row.deviceID, titleID: titleID) ?? false
        let pres = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: row,
            hasCloudFolder: effectiveCloudFolder != nil,
            macHasSave: !macSave.folders.isEmpty,
            rowBusy: rowBusy,
            hasBackups: hasBackupsDirectory,
            latestReference: latestReference,
            loc: loc,
            dateText: dateText
        )

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Space.s) {
                deviceBadgeIcon(symbol: "gamecontroller", dotTone: pres.dotTone)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pres.title)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.textPrimary)
                        .lineLimit(1)
                    Text(pres.subtitle)
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: DS.Space.s)

                if pres.isBusy {
                    ProgressView().controlSize(.small)
                }
                statusPill(text: pres.pillText, tone: pres.pillTone)
                DeviceActionPullDownButton(
                    title: loc.t("saves.actionsButton"),
                    items: pres.menuItems,
                    padID: "switch.more.\(row.deviceID.lowercased())",
                    padScope: padScope
                ) { choice in
                    handleSwitchMenuAction(choice, row: row)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 58)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(pres.accessibilitySummary)

            // PLAN-05: Show strictly two inline banners directly beneath the row (auth failure takes priority over conflict).
            if let exception = pres.inlineException {
                switchInlineExceptionBanner(exception, row: row)
            }
        }
    }

    @ViewBuilder
    private func switchInlineExceptionBanner(_ exception: DeviceInlineException, row: SwitchGameDeviceStatus) -> some View {
        switch exception {
        case .authFailed(let deviceID, let reason, let message):
            HStack(spacing: DS.Space.s) {
                Image(systemName: "key.slash.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Color.statusError)
                    .accessibilityHidden(true)
                Text(message)
                    .font(DS.Font.footnote)
                    .foregroundStyle(DS.Color.statusError)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DS.Space.s)
                Button(loc.t("switchSync.goFixSettings")) {
                    dropdowns?.close()
                    pendingConfirmation = nil
                    onRepairSwitch?(SwitchRepairRequest(deviceID: deviceID, reason: reason))
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(DS.Color.statusError.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 14)
            .padding(.bottom, 12)

        case .conflict(_, let switchTime, let cloudTime, let canUseSwitch, let canUseCloud):
            HStack(spacing: DS.Space.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DS.Color.statusWarning)
                    .accessibilityHidden(true)
                Text(String(format: loc.t("switchSync.conflictDetail"), switchTime, cloudTime))
                    .font(DS.Font.footnote)
                    .foregroundStyle(DS.Color.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DS.Space.s)
                if canUseSwitch {
                    Button(loc.t("switchSync.useSwitch")) {
                        requestSwitchRelayConfirmation(row: row, direction: .switchToCloud, resolution: .preferSwitch)
                    }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .controlSize(.small)
                }
                if canUseCloud {
                    Button(loc.t("switchSync.useCloud")) {
                        requestSwitchRelayConfirmation(row: row, direction: .cloudToSwitch, resolution: .preferCloud)
                    }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(DS.Color.statusWarning.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    // MARK: - Switch menu actions and confirmation sheets (CODE-01 + PLAN-04)

    private func handleSwitchMenuAction(_ choice: String, row: SwitchGameDeviceStatus) {
        dropdowns?.close()
        switch choice {
        case "repair":
            let reason = row.authFailureReason ?? .keyMismatch
            pendingConfirmation = nil
            onRepairSwitch?(SwitchRepairRequest(deviceID: row.deviceID, reason: reason))
        case "backups":
            NSWorkspace.shared.open(backupsDirectory)
        case "relaySwitchToCloud":
            requestSwitchRelayConfirmation(row: row, direction: .switchToCloud, resolution: .preferSwitch)
        case "relayCloudToSwitch":
            requestSwitchRelayConfirmation(row: row, direction: .cloudToSwitch, resolution: .preferCloud)
        case "conflictUseSwitch":
            requestSwitchRelayConfirmation(row: row, direction: .switchToCloud, resolution: .preferSwitch)
        case "conflictUseCloud":
            requestSwitchRelayConfirmation(row: row, direction: .cloudToSwitch, resolution: .preferCloud)
        case "directPull":
            requestSwitchDirectConfirmation(row: row, isPull: true)
        case "directPush":
            requestSwitchDirectConfirmation(row: row, isPull: false)
        default:
            break
        }
    }

    private func requestSwitchRelayConfirmation(
        row: SwitchGameDeviceStatus,
        direction: SwitchManualWriteDirection,
        resolution: SwitchSyncConflictResolution
    ) {
        guard let game, let switchSync, let cloudFolder = effectiveCloudFolder, let cloudFile = effectiveCloudFile else { return }
        guard let expectedCloud = row.cloudState.expectedEntityState else { return }

        let auth = SwitchManualWriteAuthorization(
            direction: direction,
            deviceID: row.deviceID,
            expectedUserUID: row.resolvedUID,
            titleID: game.titleID,
            slot: slot,
            includeDevice: includeDevice,
            localSavePath: localSaveURL.path,
            cloudFilePath: cloudFile.path,
            configGeneration: switchSync.configGeneration,
            expectedSwitchState: row.expectedSwitchState,
            expectedCloudState: expectedCloud,
            expectedLocalState: row.expectedLocalState,
            backupsRootPath: backupsDirectory.path
        )

        let swTime = UnifiedDeviceSavesPresentation.effectiveSwitchDisplayDate(row: row).map(dateText)
            ?? (row.hasSwitchSave ? loc.t("cloudCheck.unknownTime") : loc.t("saves.none"))
        let clTime: String = {
            if case .corrupt = row.cloudState { return loc.t("saves.status.corrupt") }
            return row.cloudSaved.map(dateText) ?? (row.hasCloudSave ? loc.t("cloudCheck.unknownTime") : loc.t("saves.none"))
        }()
        let backupShown = shortPath(backupsDirectory.path)

        if direction == .switchToCloud {
            pendingConfirmation = DeviceSavePendingConfirmation(
                kind: .switchRelay(
                    deviceName: row.deviceName,
                    localSave: localSaveURL,
                    cloudFolder: cloudFolder,
                    resolution: resolution,
                    authorization: auth
                ),
                title: String(format: loc.t("switchSync.confirm.uploadToCloudTitle"), row.deviceName),
                sourceLabel: "\(row.deviceName) #\(row.shortDeviceID)",
                sourceTimeText: swTime,
                targetLabel: loc.t("cloud.title"),
                targetTimeText: clTime,
                backupPathText: backupShown,
                extraNotice: nil,
                confirmTitle: loc.t("saves.replace"),
                destructive: true
            )
        } else {
            pendingConfirmation = DeviceSavePendingConfirmation(
                kind: .switchRelay(
                    deviceName: row.deviceName,
                    localSave: localSaveURL,
                    cloudFolder: cloudFolder,
                    resolution: resolution,
                    authorization: auth
                ),
                title: String(format: loc.t("switchSync.confirm.downloadFromCloudTitle"), row.deviceName),
                sourceLabel: loc.t("cloud.title"),
                sourceTimeText: clTime,
                targetLabel: "\(row.deviceName) #\(row.shortDeviceID)",
                targetTimeText: swTime,
                backupPathText: backupShown,
                extraNotice: nil,
                confirmTitle: loc.t("saves.replace"),
                destructive: true
            )
        }
    }

    private func requestSwitchDirectConfirmation(row: SwitchGameDeviceStatus, isPull: Bool) {
        guard let game, let switchSync else { return }
        // R3-06: Run local save scan on a background thread with generation checks instead of synchronous @MainActor disk I/O.
        confirmationPrepGeneration &+= 1
        let prepGen = confirmationPrepGeneration
        let expectedTitleID = game.titleID
        let expectedConfigGen = switchSync.configGeneration
        let capturedLocalSave = localSaveURL
        let capturedCloudFile = effectiveCloudFile
        let capturedIncludeDevice = includeDevice
        let capturedSlot = slot
        let capturedBackupsDir = backupsDirectory
        let capturedMacFoldersEmpty = macSave.folders.isEmpty
        let capturedMacNewest = macSave.newest
        let backupShown = shortPath(capturedBackupsDir.path)
        let directExtraNote = effectiveCloudFolder != nil ? loc.t("switchSync.confirm.directPropagateNote") : nil
        let pullTitle = String(format: loc.t("switchSync.askPull"), row.deviceName)
        let pushTitle = String(format: loc.t("switchSync.askPush"), row.deviceName)
        let thisMacLabel = loc.t("saves.thisMac")
        let replaceLabel = loc.t("saves.replace")
        let unknownTimeLabel = loc.t("cloudCheck.unknownTime")
        let noneLabel = loc.t("saves.none")

        Task { @MainActor in
            let localScan = await Task.detached(priority: .userInitiated) {
                CloudSaveCheck.localSave(save: capturedLocalSave, includeDevice: capturedIncludeDevice)
            }.value
            guard confirmationPrepGeneration == prepGen,
                  self.game?.titleID == expectedTitleID,
                  self.switchSync?.configGeneration == expectedConfigGen else {
                return
            }

            var effectiveRow = row
            // B02: When reliable fresh content hashes match, perform one lightweight online hash check;
            // show a short toast if still identical (no overwrite modal, backup, or baseline change), or fall back to the confirm sheet on drift.
            if UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: row, localHash: localScan?.hash),
               let localHash = localScan?.hash, !localHash.isEmpty {
                let liveCheck = await switchSync.verifyLiveSwitchHash(
                    deviceID: row.deviceID,
                    titleID: expectedTitleID,
                    includeDevice: capturedIncludeDevice,
                    expectedHash: localHash
                )
                guard confirmationPrepGeneration == prepGen,
                      self.game?.titleID == expectedTitleID,
                      self.switchSync?.configGeneration == expectedConfigGen else {
                    return
                }
                switch liveCheck {
                case .matched(let matchedHash, let matchedSaved, let matchedFiles, let matchedBytes):
                    switchSync.recordDirectAlreadySynced(
                        deviceID: row.deviceID,
                        deviceName: row.deviceName,
                        titleID: expectedTitleID,
                        hash: matchedHash,
                        saved: matchedSaved,
                        files: matchedFiles,
                        bytes: matchedBytes
                    )
                    return
                case .failed(let msg):
                    switchSync.lastSyncMessageByTitle[expectedTitleID.uppercased()] = (msg, false)
                    return
                case .changed(let liveHash, let liveSaved, let liveFiles, let liveBytes):
                    effectiveRow.switchHash = liveHash
                    effectiveRow.switchSaved = liveSaved
                    effectiveRow.switchFiles = liveFiles
                    effectiveRow.switchBytes = liveBytes
                }
            }

            let expectedLocal: SwitchExpectedEntityState = localScan?.hash.map { .present(hash: $0) } ?? .absent
            let auth = SwitchManualWriteAuthorization(
                direction: isPull ? .switchToLocal : .localToSwitch,
                deviceID: effectiveRow.deviceID,
                expectedUserUID: effectiveRow.resolvedUID,
                titleID: expectedTitleID,
                slot: capturedSlot,
                includeDevice: capturedIncludeDevice,
                localSavePath: capturedLocalSave.path,
                cloudFilePath: capturedCloudFile?.path,
                configGeneration: expectedConfigGen,
                expectedSwitchState: effectiveRow.expectedSwitchState,
                expectedCloudState: effectiveRow.cloudState.expectedEntityState,
                expectedLocalState: expectedLocal,
                backupsRootPath: capturedBackupsDir.path
            )

            let rawMacDate = localScan?.saved ?? capturedMacNewest
            let validMacDate = rawMacDate.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            let macTime = validMacDate.map(dateText) ?? (capturedMacFoldersEmpty ? noneLabel : unknownTimeLabel)
            let swTime = UnifiedDeviceSavesPresentation.effectiveSwitchDisplayDate(
                row: effectiveRow,
                localHashOverride: localScan?.hash,
                localSavedOverride: validMacDate
            ).map(dateText) ?? (effectiveRow.hasSwitchSave ? unknownTimeLabel : noneLabel)

            if isPull {
                pendingConfirmation = DeviceSavePendingConfirmation(
                    kind: .switchDirectPull(
                        deviceName: row.deviceName,
                        localSave: capturedLocalSave,
                        cloudFile: capturedCloudFile,
                        authorization: auth
                    ),
                    title: pullTitle,
                    sourceLabel: "\(row.deviceName) #\(row.shortDeviceID)",
                    sourceTimeText: swTime,
                    targetLabel: thisMacLabel,
                    targetTimeText: macTime,
                    backupPathText: backupShown,
                    extraNotice: directExtraNote,
                    confirmTitle: replaceLabel,
                    destructive: true
                )
            } else {
                pendingConfirmation = DeviceSavePendingConfirmation(
                    kind: .switchDirectPush(
                        deviceName: row.deviceName,
                        localSave: capturedLocalSave,
                        cloudFile: capturedCloudFile,
                        authorization: auth
                    ),
                    title: pushTitle,
                    sourceLabel: thisMacLabel,
                    sourceTimeText: macTime,
                    targetLabel: "\(row.deviceName) #\(row.shortDeviceID)",
                    targetTimeText: swTime,
                    backupPathText: backupShown,
                    extraNotice: directExtraNote,
                    confirmTitle: replaceLabel,
                    destructive: true
                )
            }
        }
    }

    func refreshSwitchesIfNeeded(forceDiscover: Bool) {
        guard let game, let switchSync, !switchSync.devices.isEmpty else { return }
        if forceDiscover {
            switchSync.clearSyncMessage(for: game.titleID)
        }
        let needsDiscover = forceDiscover
            || switchSync.onlineByID.isEmpty
            || switchSync.devices.contains(where: { ($0.lastHost ?? "").isEmpty })
        let titleID = game.titleID
        let localSave = localSaveURL
        let cloudFile = effectiveCloudFile
        let invalidReason = cloudConfigInvalidReason
        let slotVal = slot
        let includeDev = includeDevice
        Task {
            if needsDiscover {
                await switchSync.discoverNow().value
            }
            _ = switchSync.refreshTitle(
                titleID,
                localSave: localSave,
                cloudFile: cloudFile,
                slot: slotVal,
                includeDevice: includeDev,
                cloudConfigInvalidReason: invalidReason
            )
        }
    }
}

/// Lightweight bridge view observing `SwitchSyncStore` only when non-nil.
struct ObservedSwitchDevicesBridge<Content: View>: View {
    @ObservedObject var store: SwitchSyncStore
    let game: LibraryGame?
    let slot: Int
    let includeDevice: Bool
    let cloudFile: URL?
    let cloudState: SwitchCloudState
    @ViewBuilder let content: ([SwitchGameDeviceStatus]) -> Content

    var body: some View {
        let rows: [SwitchGameDeviceStatus] = game.map {
            store.cachedRowsIfUnloaded(
                for: $0.titleID,
                slot: slot,
                includeDevice: includeDevice,
                cloudFile: cloudFile,
                cloudState: cloudState
            )
        } ?? []
        content(rows)
    }
}
