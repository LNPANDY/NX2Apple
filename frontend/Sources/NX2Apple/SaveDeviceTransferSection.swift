import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher
import SwitchSaveSync

/// Unified fixed-height device saves card (Row 1 "This Mac", all Apple devices, and all Nintendo Switches),
/// shared by `SavesView` and `LaunchOptionsView` (Saves).
struct SaveDeviceTransferSection: View {
    let game: LibraryGame?
    @ObservedObject var model: SavesModel
    @ObservedObject var saveSettings: SaveSettingsStore
    var players: PlayerProfileStore? = nil
    var switchSync: SwitchSyncStore? = nil
    @Binding var pendingConfirmation: DeviceSavePendingConfirmation?
    @Binding var confirmedAction: DeviceSavePendingConfirmation?
    @Binding var busy: Bool
    var support: URL? = nil
    var padScope: String = "saves"
    var showSectionHeader: Bool = true
    var showDeviceNoteInline: Bool = false
    var home: String = NSHomeDirectory()
    var shortPath: (String) -> String = SaveLocationText.shown
    var running: @Sendable (String) -> Bool = { SaveTransfer.runningOnMac(titleID: $0) }
    var onMacSaveChanged: () -> Void = {}
    var onRepairSwitch: ((SwitchRepairRequest) -> Void)? = nil

    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var focus: PadFocus
    @Environment(\.launcherDropdownHost) var dropdowns
    @State private var result: (text: String, ok: Bool)?
    @State private var cachedMacCloudState: SwitchCloudState = .disabled
    @State private var cachedMacHash: String?
    @State private var cachedMacSaved: Date?
    @State private var cachedMacBaseHash: String?
    @State private var cachedPendingPull = false
    @State private var macSnapshotGeneration: UInt64 = 0
    /// R3-06: Confirmation-prep generation guard so stale async scans cannot pop a sheet after switching games/players or closing.
    @State var confirmationPrepGeneration: UInt64 = 0

    var engine: (any SaveEngine)? { game.map { SaveEngines.forApp($0.appPath, titleID: $0.titleID) } }
    var engineManaged: Bool { engine?.managesSavesInLauncher ?? true }
    private var isExternalMacNativeGames: Bool { engine is MacNativeGamesSaveEngine }
    private var isSharedMacNativeGames: Bool { engine is MngSharedDmSaveEngine }
    var macSave: SaveTransfer.Contents { model.macSave }
    var backupsDirectory: URL { URL(fileURLWithPath: localSaveURL.path + "-backups", isDirectory: true) }
    var hasBackupsDirectory: Bool { FileManager.default.fileExists(atPath: backupsDirectory.path) }

    var body: some View {
        let _ = saveSettings.revision
        if let switchSync {
            ObservedSwitchDevicesBridge(
                store: switchSync,
                game: game,
                slot: slot,
                includeDevice: includeDevice,
                cloudFile: effectiveCloudFile,
                cloudState: cachedMacCloudState
            ) { switchRows in
                unifiedBody(switchRows: switchRows)
            }
        } else {
            unifiedBody(switchRows: [])
        }
    }

    @ViewBuilder
    private func unifiedBody(switchRows: [SwitchGameDeviceStatus]) -> some View {
        let appleRows = model.appleRows
        let merged = UnifiedDeviceSavesPresentation.mergeRows(appleRows: appleRows, switchRows: switchRows)
        let macCloudRelation = SwitchSyncBridge.evaluateMacCloudRelation(
            localHash: cachedMacHash,
            baseHash: cachedMacBaseHash,
            cloudState: cachedMacCloudState,
            hasPendingPullJournal: cachedPendingPull
        )
        let latestRef = LatestSaveReference.compute(
            macHash: cachedMacHash,
            macSaved: cachedMacSaved ?? macSave.newest,
            cloudState: cachedMacCloudState,
            switchRows: switchRows,
            macCloudRelation: macCloudRelation
        )
        let macBaseline = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: cachedMacHash,
            localSaved: cachedMacSaved ?? macSave.newest,
            baseHash: cachedMacBaseHash,
            cloudState: cachedMacCloudState,
            hasPendingPullJournal: cachedPendingPull,
            latestReference: latestRef,
            loc: loc,
            dateText: dateText
        )
        let isRefreshingAny = model.isReading || (switchSync?.discovering == true)
        let canRefreshAny = !busy && !isRefreshingAny

        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(spacing: DS.Space.s) {
                if showSectionHeader {
                    Text(loc.t("saves.deviceSection"))
                        .font(DS.Font.headline)
                        .foregroundStyle(DS.Color.textSecondary)
                        .padding(.leading, 2)
                }
                Spacer(minLength: 0)
                Button {
                    refreshAllDevices()
                } label: {
                    HStack(spacing: 5) {
                        if isRefreshingAny {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(loc.t("dev.refresh"))
                    }
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(!canRefreshAny)
                .padTarget("saves.refresh", scope: padScope, enabled: canRefreshAny) {
                    if canRefreshAny { refreshAllDevices() }
                }
            }

            VStack(spacing: 0) {
                // PLAN-02: Row 1 is always the read-only "This Mac" baseline row with no action menu.
                macBaselineRow(macBaseline)

                if merged.isEmpty {
                    CardDivider()
                    noExternalDevicesRow
                } else {
                    ForEach(merged) { item in
                        CardDivider()
                        switch item {
                        case .apple(let row):
                            appleDeviceRow(row, latestSavedAt: latestRef.savedAt)
                        case .nintendoSwitch(let row):
                            switchDeviceRow(row, latestReference: latestRef)
                        }
                    }
                }
            }
            .buttonStyle(LauncherSecondaryButtonStyle())
            .background(LauncherPalette.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(LauncherPalette.cardBorder))

            if busy {
                HStack(spacing: DS.Space.s) {
                    ProgressView().controlSize(.small)
                    Text(loc.t("saves.copying"))
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.textSecondary)
                }
            } else if let result {
                feedbackLine(text: result.text, ok: result.ok)
            }

            if let game, let msg = switchSync?.lastSyncMessageByTitle[game.titleID.uppercased()], !msg.ok {
                let expectedCount = switchSync?.devices.count ?? 0
                let allFreshAndSynced = expectedCount > 0
                    && switchRows.count >= expectedCount
                    && switchRows.allSatisfy { $0.isOnline && $0.isFreshQuery && !$0.isFromOfflineCache && !$0.authFailed && ($0.errorMessage ?? "").isEmpty && $0.consistency == .synced }
                if !allFreshAndSynced {
                    feedbackLine(text: msg.text, ok: false)
                }
            }

            if showDeviceNoteInline {
                Text(loc.t("saves.noteUnified"))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !engineManaged, isExternalMacNativeGames {
                Text(loc.t("mng.saves.externalNote"))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isSharedMacNativeGames && !showSectionHeader {
                Text(loc.t("mng.saves.sharedNote"))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if let titleID = game?.titleID {
                switchSync?.registerActiveVisibleTitle(titleID)
            }
            reloadMacBaselineSnapshot()
            refreshSwitchesIfNeeded(forceDiscover: false)
        }
        .onDisappear {
            confirmationPrepGeneration &+= 1
            if let titleID = game?.titleID {
                switchSync?.unregisterActiveVisibleTitle(titleID)
            }
        }
        .onChange(of: game?.titleID ?? "") { newTitle in
            confirmationPrepGeneration &+= 1
            pendingConfirmation = nil
            result = nil
            if !newTitle.isEmpty {
                switchSync?.registerActiveVisibleTitle(newTitle)
            }
            reloadMacBaselineSnapshot()
            refreshSwitchesIfNeeded(forceDiscover: false)
        }
        .onChange(of: players?.active.id ?? "") { _ in
            confirmationPrepGeneration &+= 1
            pendingConfirmation = nil
            updateModelTemplateFromSettings()
            reloadMacBaselineSnapshot()
            refreshSwitchesIfNeeded(forceDiscover: false)
        }
        .onChange(of: saveSettings.revision) { _ in
            confirmationPrepGeneration &+= 1
            pendingConfirmation = nil
            updateModelTemplateFromSettings()
            reloadMacBaselineSnapshot()
            refreshSwitchesIfNeeded(forceDiscover: false)
        }
        .onChange(of: switchSync?.titleStatuses[(game?.titleID ?? "").uppercased()] ?? []) { _ in
            reloadMacBaselineSnapshot()
        }
        .onChange(of: confirmedAction?.id) { _ in
            guard let action = confirmedAction else { return }
            confirmedAction = nil
            executeConfirmedAction(action)
        }
    }

    // MARK: - Fixed-height row components

    private func macBaselineRow(_ baseline: MacBaselinePresentation) -> some View {
        HStack(spacing: DS.Space.s) {
            deviceBadgeIcon(symbol: "desktopcomputer", dotTone: baseline.dotTone)
            VStack(alignment: .leading, spacing: 2) {
                Text(baseline.title)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.textPrimary)
                    .lineLimit(1)
                Text(baseline.subtitle)
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: DS.Space.s)
            statusPill(text: baseline.pillText, tone: baseline.pillTone)
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(baseline.title), \(baseline.pillText), \(baseline.subtitle)")
    }

    private var noExternalDevicesRow: some View {
        HStack(spacing: DS.Space.s) {
            Image(systemName: "cable.connector.horizontal")
                .font(.system(size: 14, weight: .light))
                .foregroundStyle(DS.Color.textSecondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(loc.t("saves.noExternalDevices"))
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(minHeight: 48)
    }

    private func appleDeviceRow(_ row: SavesModel.AppleRowState, latestSavedAt: Date?) -> some View {
        let pres = UnifiedDeviceSavesPresentation.appleRowPresentation(
            row: row,
            macSave: macSave,
            latestSavedAt: latestSavedAt,
            engineManaged: engineManaged,
            busy: busy,
            hasBackups: hasBackupsDirectory,
            duplicateName: model.hasDuplicateName(row.device.name),
            loc: loc,
            dateText: dateText
        )
        return HStack(spacing: DS.Space.s) {
            deviceBadgeIcon(symbol: pres.symbolName, dotTone: pres.dotTone)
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

            if pres.isReading {
                ProgressView().controlSize(.small)
            }
            statusPill(text: pres.pillText, tone: pres.pillTone)
            DeviceActionPullDownButton(
                title: loc.t("saves.actionsButton"),
                items: pres.menuItems,
                padID: "saves.apple.\(row.device.id)",
                padScope: padScope
            ) { choice in
                handleAppleMenuAction(choice, row: row)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pres.accessibilitySummary)
    }

    func deviceBadgeIcon(symbol: String, dotTone: DeviceStatusTone) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(DS.Color.symbolDefault)
                .frame(width: 24, height: 24)
            Circle()
                .fill(toneColor(dotTone))
                .frame(width: 8, height: 8)
                .overlay(Circle().strokeBorder(LauncherPalette.card, lineWidth: 1.5))
                .offset(x: 2, y: 2)
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    func statusPill(text: String, tone: DeviceStatusTone) -> some View {
        let fg: Color = {
            switch tone {
            case .neutral: return DS.Color.textSecondary
            case .ready: return DS.Color.statusSuccess
            case .info: return LauncherPalette.accent
            case .warning: return DS.Color.statusWarning
            case .error: return DS.Color.statusError
            }
        }()
        let bg = fg.opacity(tone == .neutral ? 0.10 : 0.14)
        // Visual alignment fix: fixed 24pt pill height with Manrope 11.5 semibold centered on the same vertical axis as the 34pt Actions button.
        return Text(text)
            .font(DS.Font.callout.weight(.semibold))
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 24, alignment: .center)
            .background(bg, in: Capsule())
    }

    func toneColor(_ tone: DeviceStatusTone) -> Color {
        switch tone {
        case .neutral: return LauncherPalette.unbuilt
        case .ready: return LauncherPalette.ready
        case .info: return LauncherPalette.accent
        case .warning: return LauncherPalette.building
        case .error: return DS.Color.statusError
        }
    }

    private func feedbackLine(text: String, ok: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? DS.Color.statusSuccess : DS.Color.statusWarning)
                .accessibilityHidden(true)
            Text(text)
                .font(DS.Font.callout)
                .foregroundStyle(ok ? DS.Color.textSecondary : CloudSavesCard.attention)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 2)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Apple menu actions and confirmation sheets (CODE-01 + PLAN-04)

    private func handleAppleMenuAction(_ choice: String, row: SavesModel.AppleRowState) {
        dropdowns?.close()
        switch choice {
        case "backups":
            NSWorkspace.shared.open(backupsDirectory)
        case "toDevice":
            requestAppleConfirmation(replacing: .device, row: row)
        case "toMac":
            requestAppleConfirmation(replacing: .mac, row: row)
        default:
            break
        }
    }

    private func requestAppleConfirmation(replacing: SaveTransfer.Side, row: SavesModel.AppleRowState) {
        result = nil
        guard let game else { return }
        guard !running(game.titleID) else {
            result = (String(format: loc.t("saves.running"), game.displayName(loc.lang)), false)
            return
        }
        guard !row.isStaleCache, let transfer = row.transfer, case .ready(let deviceContents) = row.status else {
            result = (loc.t("switchSync.errStaleCache"), false)
            return
        }

        // R3-03 + R3-06: Scan local save hash and device digest on the serial background queue instead of blocking the main thread.
        confirmationPrepGeneration &+= 1
        let prepGen = confirmationPrepGeneration
        let expectedTitleID = game.titleID
        let expectedMacPath = transfer.macSave.standardizedFileURL.path
        let deviceID = row.device.id
        let deviceName = row.device.name
        let bundleID = transfer.bundle
        let macTimeText = macSave.newest.map(dateText) ?? (macSave.folders.isEmpty ? loc.t("saves.none") : loc.t("cloudCheck.unknownTime"))
        let devTimeText = deviceContents.newest.map(dateText) ?? (deviceContents.folders.isEmpty ? loc.t("saves.none") : loc.t("cloudCheck.unknownTime"))
        let backupShown = shortPath(transfer.backups.path)
        let titleText = String(format: loc.t(replacing == .device ? "saves.askToDevice" : "saves.askToMac"), deviceName)
        let thisMacLabel = loc.t("saves.thisMac")
        let replaceLabel = loc.t("saves.replace")
        let noCASNote = loc.t("saves.confirm.appleDeviceNoCASNote")
        let failedFmt = loc.t("saves.failed")
        let errorFormatter = message

        busy = true
        model.enqueueSerialRead { () -> Result<(sourceRootPath: String, macHash: String?, deviceDigest: String?), Error> in
            do {
                let sourceRoot = transfer.effectiveMacSourceRoot()
                let macHash = CloudSaveCheck.localSave(save: sourceRoot, includeDevice: transfer.userSlot == 1)?.hash
                let deviceDigest: String?
                if !deviceContents.folders.isEmpty, !deviceContents.resolvedBase.isEmpty {
                    deviceDigest = try transfer.snapshotDeviceContentDigest(
                        at: deviceContents.resolvedBase,
                        folders: deviceContents.folders
                    )
                } else {
                    deviceDigest = nil
                }
                return .success((sourceRoot.standardizedFileURL.path, macHash, deviceDigest))
            } catch {
                return .failure(error)
            }
        } completion: { outcome in
            busy = false
            guard confirmationPrepGeneration == prepGen,
                  self.game?.titleID == expectedTitleID,
                  model.template.macSave.standardizedFileURL.path == expectedMacPath else {
                return
            }
            switch outcome {
            case .failure(let err):
                result = (String(format: failedFmt, errorFormatter(err, deviceName)), false)
            case .success(let snap):
                if replacing == .device {
                    pendingConfirmation = DeviceSavePendingConfirmation(
                        kind: .macToApple(
                            deviceID: deviceID,
                            deviceName: deviceName,
                            bundleID: bundleID,
                            macSavePath: expectedMacPath,
                            macSourcePath: snap.sourceRootPath,
                            expectedMacHash: snap.macHash,
                            expectedDeviceBase: deviceContents.resolvedBase,
                            expectedDeviceManifest: deviceContents.manifest,
                            expectedDeviceNewest: deviceContents.newest,
                            expectedDeviceFolders: deviceContents.folders,
                            expectedDeviceContentDigest: snap.deviceDigest
                        ),
                        title: titleText,
                        sourceLabel: thisMacLabel,
                        sourceTimeText: macTimeText,
                        targetLabel: deviceName,
                        targetTimeText: devTimeText,
                        backupPathText: backupShown,
                        extraNotice: noCASNote,
                        confirmTitle: replaceLabel,
                        destructive: true
                    )
                } else {
                    pendingConfirmation = DeviceSavePendingConfirmation(
                        kind: .appleToMac(
                            deviceID: deviceID,
                            deviceName: deviceName,
                            bundleID: bundleID,
                            macSavePath: expectedMacPath,
                            macSourcePath: snap.sourceRootPath,
                            expectedMacHash: snap.macHash,
                            expectedDeviceBase: deviceContents.resolvedBase,
                            expectedDeviceManifest: deviceContents.manifest,
                            expectedDeviceNewest: deviceContents.newest,
                            expectedDeviceFolders: deviceContents.folders,
                            expectedDeviceContentDigest: snap.deviceDigest
                        ),
                        title: titleText,
                        sourceLabel: deviceName,
                        sourceTimeText: devTimeText,
                        targetLabel: thisMacLabel,
                        targetTimeText: macTimeText,
                        backupPathText: backupShown,
                        extraNotice: nil,
                        confirmTitle: replaceLabel,
                        destructive: true
                    )
                }
            }
        }
    }

    // MARK: - Unified post-confirm execution dispatch (CODE-01 + CODE-10 + R2-01)

    private func executeConfirmedAction(_ action: DeviceSavePendingConfirmation) {
        switch action.kind {
        case .appleToMac(let deviceID, let deviceName, let bundleID, let macSavePath, let macSourcePath, let expectedMacHash, let expectedBase, let expectedManifest, let expectedNewest, let expectedFolders, let expectedDigest):
            executeAppleTransfer(
                replacing: .mac,
                deviceID: deviceID,
                deviceName: deviceName,
                bundleID: bundleID,
                macSavePath: macSavePath,
                macSourcePath: macSourcePath,
                expectedMacHash: expectedMacHash,
                expectedDeviceBase: expectedBase,
                expectedDeviceManifest: expectedManifest,
                expectedDeviceNewest: expectedNewest,
                expectedDeviceFolders: expectedFolders,
                expectedDeviceContentDigest: expectedDigest
            )
        case .macToApple(let deviceID, let deviceName, let bundleID, let macSavePath, let macSourcePath, let expectedMacHash, let expectedBase, let expectedManifest, let expectedNewest, let expectedFolders, let expectedDigest):
            executeAppleTransfer(
                replacing: .device,
                deviceID: deviceID,
                deviceName: deviceName,
                bundleID: bundleID,
                macSavePath: macSavePath,
                macSourcePath: macSourcePath,
                expectedMacHash: expectedMacHash,
                expectedDeviceBase: expectedBase,
                expectedDeviceManifest: expectedManifest,
                expectedDeviceNewest: expectedNewest,
                expectedDeviceFolders: expectedFolders,
                expectedDeviceContentDigest: expectedDigest
            )
        case .switchDirectPull(_, let localSave, let cloudFile, let auth):
            guard let game, let switchSync else { return }
            _ = switchSync.pullToMac(
                deviceID: auth.deviceID,
                titleID: game.titleID,
                localSave: localSave,
                cloudFile: cloudFile,
                slot: auth.slot,
                includeDevice: auth.includeDevice,
                authorization: auth,
                isMacGameRunning: { running(game.titleID) }
            )
        case .switchDirectPush(_, let localSave, let cloudFile, let auth):
            guard let game, let switchSync else { return }
            _ = switchSync.pushFromMac(
                deviceID: auth.deviceID,
                titleID: game.titleID,
                localSave: localSave,
                cloudFile: cloudFile,
                slot: auth.slot,
                includeDevice: auth.includeDevice,
                authorization: auth,
                isMacGameRunning: { running(game.titleID) }
            )
        case .switchRelay(_, let localSave, let cloudFolder, let resolution, let auth):
            guard let game, let switchSync else { return }
            _ = switchSync.relaySyncWithCloud(
                deviceID: auth.deviceID,
                titleID: game.titleID,
                localSave: localSave,
                cloudFolder: cloudFolder,
                slot: auth.slot,
                includeDevice: auth.includeDevice,
                isMacGameRunning: { running(game.titleID) },
                resolution: resolution,
                expectedSnapshots: nil,
                authorization: auth
            )
        }
    }

    private func executeAppleTransfer(
        replacing: SaveTransfer.Side,
        deviceID: String,
        deviceName: String,
        bundleID: String,
        macSavePath: String,
        macSourcePath: String,
        expectedMacHash: String?,
        expectedDeviceBase: String,
        expectedDeviceManifest: [SaveTransfer.FileManifestEntry],
        expectedDeviceNewest: Date?,
        expectedDeviceFolders: [String],
        expectedDeviceContentDigest: String?
    ) {
        guard let game else { return }
        // CODE-01: Strictly validate bound row, bundle, and local path so the wrong device is never written.
        guard model.template.macSave.standardizedFileURL.path == macSavePath,
              let row = model.row(for: deviceID),
              let transfer = row.transfer,
              transfer.device == deviceID,
              transfer.bundle == bundleID else {
            result = (loc.t("switchSync.errAuthorizationStale"), false)
            return
        }
        let titleID = game.titleID
        let gameName = game.displayName(loc.lang)
        if running(titleID) {
            result = (String(format: loc.t("saves.running"), gameName), false)
            return
        }
        busy = true
        let runningCheck = running
        let copiedBackupFmt = loc.t("saves.copiedBackup")
        let copiedText = loc.t("saves.copied")
        let failedFmt = loc.t("saves.failed")
        let pathFormatter = shortPath
        let errorFormatter = message
        // R2-03A: Queue writes on the shared serial SavesModel worker (priority after in-flight devicectl exits, max concurrency 1, resumes interrupted reads).
        model.enqueuePriorityWrite(deviceID: deviceID) { () -> (String, Bool) in
            do {
                let backup: URL?
                if replacing == .device {
                    backup = try transfer.macToDevice(
                        isRunning: { runningCheck(titleID) },
                        expectedMacSourcePath: macSourcePath,
                        expectedMacHash: .some(expectedMacHash),
                        expectedDeviceBase: expectedDeviceBase,
                        expectedDeviceManifest: expectedDeviceManifest,
                        expectedDeviceNewest: .some(expectedDeviceNewest),
                        expectedDeviceFolders: expectedDeviceFolders,
                        expectedDeviceContentDigest: .some(expectedDeviceContentDigest)
                    )
                } else {
                    backup = try transfer.deviceToMac(
                        isRunning: { runningCheck(titleID) },
                        expectedMacSourcePath: macSourcePath,
                        expectedMacHash: .some(expectedMacHash),
                        expectedDeviceBase: expectedDeviceBase,
                        expectedDeviceManifest: expectedDeviceManifest,
                        expectedDeviceNewest: .some(expectedDeviceNewest),
                        expectedDeviceFolders: expectedDeviceFolders,
                        expectedDeviceContentDigest: .some(expectedDeviceContentDigest)
                    )
                }
                return (backup.map { String(format: copiedBackupFmt, pathFormatter($0.path)) } ?? copiedText, true)
            } catch {
                return (String(format: failedFmt, errorFormatter(error, deviceName)), false)
            }
        } completion: { outcome in
            busy = false
            result = outcome
            if replacing == .mac && outcome.1 {
                saveSettings.notifySaveChanged()
                onMacSaveChanged()
            }
            reloadMacBaselineSnapshot()
            focus.focused = padScope == "saves" ? "saves.done" : "opt.done"
        }
    }

    // MARK: - Refresh and helpers

    private func refreshAllDevices() {
        reloadMacBaselineSnapshot()
        model.refresh()
        refreshSwitchesIfNeeded(forceDiscover: true)
    }

    /// R2-09: Runs local scans and cloud archive verification off the main thread with generation guards.
    func reloadMacBaselineSnapshot() {
        guard let game else { return }
        macSnapshotGeneration &+= 1
        let targetGen = macSnapshotGeneration
        let saveURL = localSaveURL
        let incDev = includeDevice
        let cloudFolder = effectiveCloudFolder
        let invalidReason = cloudConfigInvalidReason
        let title = game.titleID
        let slotVal = slot

        Task {
            let snap: (pendingPull: Bool, baseHash: String?, localHash: String?, localSaved: Date?, cloudState: SwitchCloudState) = await Task.detached(priority: .userInitiated) {
                let pending = CloudSaveCheck.hasPendingPullJournal(save: saveURL)
                let base = CloudSaveCheck.base(save: saveURL)
                let local = CloudSaveCheck.localSave(save: saveURL, includeDevice: incDev)
                let cloud = SwitchSyncBridge.inspectCloudState(
                    cloudFolder: cloudFolder,
                    cloudConfigInvalidReason: invalidReason,
                    titleID: title,
                    slot: slotVal,
                    downloadTimeout: 0.0
                )
                return (pending, base, local?.hash, local?.saved, cloud)
            }.value
            guard macSnapshotGeneration == targetGen else { return }
            cachedPendingPull = snap.pendingPull
            cachedMacBaseHash = snap.baseHash
            cachedMacHash = snap.localHash
            cachedMacSaved = snap.localSaved
            cachedMacCloudState = snap.cloudState
        }
    }

    private func updateModelTemplateFromSettings() {
        guard let game else { return }
        let resolved = resolvedMacSave(for: game)
        let appEngine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
        let isDm = appEngine is DmSaveEngine
        let slotVal = isDm ? (players?.active.effectiveSlot ?? 1) : 1
        let effectiveMacSave = isDm ? (players?.active.saveFolder(base: resolved.save, engine: appEngine) ?? resolved.save) : resolved.save
        let updated = SaveTransfer(
            titleID: game.titleID,
            macSave: effectiveMacSave,
            legacySave: slotVal == 1 ? resolved.legacy : nil,
            device: model.template.device,
            bundle: model.template.bundle,
            devicectl: model.template.devicectl,
            userSlot: slotVal
        )
        model.updateTemplate(updated)
    }

    private func resolvedMacSave(for game: LibraryGame) -> (save: URL, legacy: URL?) {
        let override = saveSettings.game(game.titleID)
        let appEngine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
        if let support {
            return SaveTransfer.macSave(
                titleID: game.titleID,
                appPath: game.appPath,
                global: saveSettings.global,
                game: override,
                support: support,
                engine: appEngine
            )
        }
        return SaveTransfer.macSave(
            titleID: game.titleID,
            appPath: game.appPath,
            global: saveSettings.global,
            game: override,
            engine: appEngine
        )
    }

    func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = loc.lang == .zh ? Locale(identifier: "zh_Hans") : (Locale.current.identifier.hasPrefix("zh") ? Locale(identifier: "en_US") : .current)
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: date)
    }

    private func message(_ error: Error, deviceName: String) -> String {
        switch error as? SaveTransfer.Failure {
        case .noMacSave: return loc.t("saves.noMacSave")
        case .noDeviceSave: return String(format: loc.t("saves.noDeviceSave"), deviceName)
        case .gameRunning: return String(format: loc.t("saves.running"), game?.displayName(loc.lang) ?? "")
        case .pendingPullJournal: return loc.t("cloud.sync.pendingPull")
        case .saveLocked: return loc.t("switchSync.errLocked")
        case .authorizationStale: return loc.t("switchSync.errAuthorizationStale")
        case .device(let line): return line
        case .timeout: return String(format: loc.t("saves.timeout"), deviceName)
        case .partialDeviceWrite(let copied, let failedFolder, let backup, let detail):
            let backupText = backup.map { shortPath($0.path) } ?? "-"
            return String(format: loc.t("saves.partialDeviceWrite"), copied.joined(separator: ", "), failedFolder, backupText, detail)
        case nil: return error.localizedDescription
        }
    }
}
