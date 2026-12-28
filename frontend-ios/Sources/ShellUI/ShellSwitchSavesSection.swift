import SwiftUI

/// Compact Nintendo Switch device list on the game detail screen (matches Mac: 1 primary action + `...` menu when iCloud is on, direct pull/push when off).
struct ShellSwitchSavesSection: View {
    let gameID: String
    let rows: [SwitchGameRowState]
    let actions: ShellActions

    private struct PendingDirect: Identifiable {
        let id = UUID()
        /// R2-02: Freeze the full operation snapshot before presenting the sheet and pass it through for lock verification.
        let request: SwitchManualActionRequest
        var deviceID: String { request.deviceID }
        var deviceName: String { request.deviceName }
        var isPull: Bool { request.kind == .directPullFromSwitch }
    }

    private struct PendingConflict: Identifiable {
        let id = UUID()
        let deviceID: String
        let deviceName: String
        let hasSwitchSave: Bool
        let hasCloudSave: Bool
        let switchToCloudRequest: SwitchManualActionRequest
        let cloudToSwitchRequest: SwitchManualActionRequest
    }

    private struct PendingRelayConfirm: Identifiable {
        let id = UUID()
        /// R2-02: Freeze the full relay authorization snapshot (including corrupt original SHA-256) before presenting the sheet.
        let request: SwitchManualActionRequest
        var preferSwitch: Bool { request.kind == .relaySwitchToCloud }
    }

    @State private var busyDeviceID: String?
    @State private var refreshing = false
    @State private var statusMessage: String?
    @State private var pendingDirect: PendingDirect?
    @State private var pendingRelayConfirm: PendingRelayConfirm?
    @State private var pendingConflict: PendingConflict?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if rows.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "gamecontroller")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ShellStrings.text("No Switch consoles paired yet"))
                            .shellType(ShellType.settingLabel)
                        Text(ShellStrings.text("Open Settings → Nintendo Switch to scan and pair a console."))
                            .shellType(ShellType.note)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                ForEach(rows) { row in
                    switchRow(row)
                    if row.id != rows.last?.id {
                        Divider().opacity(0.35)
                    }
                }
            }

            if let statusMessage {
                Text(statusMessage)
                    .shellType(ShellType.note)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: gameID) {
            await actions.onRefreshSwitchSaves?(gameID)
        }
        .alert(
            pendingDirect?.isPull == true
                ? ShellStrings.text("Pull save from Switch?")
                : ShellStrings.text("Push save to Switch?"),
            isPresented: Binding(get: { pendingDirect != nil }, set: { if !$0 { pendingDirect = nil } })
        ) {
            Button(ShellStrings.text("Cancel"), role: .cancel) { pendingDirect = nil }
            Button(ShellStrings.text("Replace"), role: .destructive) {
                guard let req = pendingDirect else { return }
                pendingDirect = nil
                runDirect(req)
            }
        } message: {
            if pendingDirect?.isPull == true {
                Text(ShellStrings.text("Your current local save will be backed up before replacing."))
            } else {
                Text(ShellStrings.text("The current Switch save will be backed up to save-backups before replacing."))
            }
        }
        .alert(
            pendingRelayConfirm?.preferSwitch == true
                ? ShellStrings.text("Keep Switch save")
                : ShellStrings.text("Keep iCloud save"),
            isPresented: Binding(get: { pendingRelayConfirm != nil }, set: { if !$0 { pendingRelayConfirm = nil } })
        ) {
            Button(ShellStrings.text("Cancel"), role: .cancel) { pendingRelayConfirm = nil }
            Button(ShellStrings.text("Replace"), role: .destructive) {
                guard let req = pendingRelayConfirm else { return }
                pendingRelayConfirm = nil
                runFrozenRequest(req.request)
            }
        } message: {
            Text(ShellStrings.text("The replaced save will be backed up to save-backups before overwriting."))
        }
        .confirmationDialog(
            ShellStrings.text("Both Switch and iCloud saves changed"),
            isPresented: Binding(get: { pendingConflict != nil }, set: { if !$0 { pendingConflict = nil } }),
            titleVisibility: .visible
        ) {
            if pendingConflict?.hasSwitchSave == true {
                Button(ShellStrings.text("Keep Switch save")) {
                    guard let c = pendingConflict else { return }
                    pendingConflict = nil
                    runFrozenRequest(c.switchToCloudRequest)
                }
            }
            if pendingConflict?.hasCloudSave == true {
                Button(ShellStrings.text("Keep iCloud save")) {
                    guard let c = pendingConflict else { return }
                    pendingConflict = nil
                    runFrozenRequest(c.cloudToSwitchRequest)
                }
            }
            Button(ShellStrings.text("Cancel"), role: .cancel) { pendingConflict = nil }
        }
    }

    private func switchRow(_ row: SwitchGameRowState) -> some View {
        let isRowBusy = busyDeviceID == row.deviceID
        // PLAN-05 + PLAN-08: Disable writes for offline, cached, non-fresh, error, busy, paused, or auth-failed rows.
        let canSync = row.isOnline && row.isFreshQuery && !row.isFromOfflineCache && !row.authFailed && !row.isBusy && !row.isPaused && (row.errorMessage ?? "").isEmpty && !isRowBusy && busyDeviceID == nil && !refreshing
        let statusColor: Color = {
            if row.authFailed { return .red }
            if row.isBusy || row.isPaused { return .orange }
            return row.isOnline ? .green : .gray
        }()
        let stateText: String = {
            if row.authFailed { return ShellStrings.text("Auth failed") }
            if row.isBusy { return ShellStrings.text("Game running") }
            if row.isPaused { return ShellStrings.text("Paused") }
            return row.isOnline ? ShellStrings.text("Online") : ShellStrings.text("Offline")
        }()
        let detailText: String = {
            if row.authFailed || row.isBusy || row.isPaused { return stateText }
            var parts = [stateText]
            if row.hasSwitchSave {
                if let saved = row.savedLabel, !saved.isEmpty {
                    parts.append(ShellStrings.text("Saved \(saved)"))
                } else {
                    parts.append(ShellStrings.text("Save available"))
                }
            } else {
                parts.append(ShellStrings.text("No save"))
            }
            return parts.joined(separator: " · ")
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Image(systemName: "gamecontroller")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(row.deviceName) #\(row.shortID)")
                        .shellType(ShellType.settingLabel)
                        .lineLimit(1)
                    Text(detailText)
                        .shellType(ShellType.note)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)

                if isRowBusy || refreshing {
                    ProgressView().controlSize(.small)
                } else if row.authFailed {
                    Text(ShellStrings.text("Auth failed"))
                        .shellText(12.5, .semibold, relativeTo: .footnote)
                        .foregroundStyle(.red)
                } else if row.hasCloudRelay {
                    cloudCentricTrailing(row: row, canSync: canSync)
                } else {
                    directOnlyTrailing(row: row, canSync: canSync)
                }
            }

            if row.hasCloudRelay && row.consistency == .conflict && !row.authFailed {
                HStack(spacing: 8) {
                    if row.hasSwitchSave {
                        Button(ShellStrings.text("Keep Switch save")) {
                            pendingRelayConfirm = PendingRelayConfirm(
                                request: SwitchManualActionRequest.freeze(kind: .relaySwitchToCloud, from: row)
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canSync)
                    }
                    if row.hasCloudSave && !row.cloudCorrupt {
                        Button(ShellStrings.text("Keep iCloud save")) {
                            pendingRelayConfirm = PendingRelayConfirm(
                                request: SwitchManualActionRequest.freeze(kind: .relayCloudToSwitch, from: row)
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canSync)
                    }
                }
                .padding(.leading, 18)
            }

            if let err = row.errorMessage, !err.isEmpty, !row.authFailed {
                Text(err)
                    .shellType(ShellType.note)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func cloudCentricTrailing(row: SwitchGameRowState, canSync: Bool) -> some View {
        HStack(spacing: 8) {
            switch row.consistency {
            case .synced, .switchNewer:
                Text(ShellStrings.text("Latest"))
                    .shellText(12.5, .semibold, relativeTo: .footnote)
                    .foregroundStyle(.green)
            case .noSave:
                Text(ShellStrings.text("No save"))
                    .shellText(12.5, .medium, relativeTo: .footnote)
                    .foregroundStyle(.secondary)
            case .localOrCloudNewer:
                if actions.onExecuteSwitchManualAction != nil || actions.onRelaySyncSwitchWithCloud != nil {
                    Button(ShellStrings.text("Older save")) {
                        pendingRelayConfirm = PendingRelayConfirm(
                            request: SwitchManualActionRequest.freeze(kind: .relayCloudToSwitch, from: row)
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canSync)
                } else {
                    Text(ShellStrings.text("Older save"))
                        .shellText(12.5, .medium, relativeTo: .footnote)
                        .foregroundStyle(.orange)
                }
            case .conflict:
                Text(ShellStrings.text("Conflict"))
                    .shellText(12.5, .semibold, relativeTo: .footnote)
                    .foregroundStyle(.orange)
            }
            overflowMenu(row: row, canSync: canSync, includeDirect: true)
        }
    }

    @ViewBuilder
    private func directOnlyTrailing(row: SwitchGameRowState, canSync: Bool) -> some View {
        HStack(spacing: 6) {
            if actions.onExecuteSwitchManualAction != nil || actions.onPullSwitchToLocal != nil {
                Button(ShellStrings.text("Pull")) {
                    pendingDirect = PendingDirect(
                        request: SwitchManualActionRequest.freeze(kind: .directPullFromSwitch, from: row)
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canSync || !row.hasSwitchSave)
            }
            if actions.onExecuteSwitchManualAction != nil || actions.onPushLocalToSwitch != nil {
                Button(ShellStrings.text("Push")) {
                    pendingDirect = PendingDirect(
                        request: SwitchManualActionRequest.freeze(kind: .directPushToSwitch, from: row)
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canSync)
            }
            overflowMenu(row: row, canSync: canSync, includeDirect: false)
        }
    }

    private func overflowMenu(row: SwitchGameRowState, canSync: Bool, includeDirect: Bool) -> some View {
        Menu {
            if actions.onRefreshSwitchSaves != nil {
                Button {
                    Task {
                        refreshing = true
                        await actions.onRefreshSwitchSaves?(gameID)
                        refreshing = false
                    }
                } label: {
                    Label(ShellStrings.text("Refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(refreshing || busyDeviceID != nil)
            }
            if includeDirect {
                Divider()
                if row.consistency == .switchNewer && (actions.onExecuteSwitchManualAction != nil || actions.onRelaySyncSwitchWithCloud != nil) {
                    Button {
                        pendingRelayConfirm = PendingRelayConfirm(
                            request: SwitchManualActionRequest.freeze(kind: .relaySwitchToCloud, from: row)
                        )
                    } label: {
                        Label(ShellStrings.text("Upload to iCloud"), systemImage: "icloud.and.arrow.up")
                    }
                    .disabled(!canSync || !row.hasSwitchSave)
                }
                if actions.onExecuteSwitchManualAction != nil || actions.onPullSwitchToLocal != nil {
                    Button {
                        pendingDirect = PendingDirect(
                            request: SwitchManualActionRequest.freeze(kind: .directPullFromSwitch, from: row)
                        )
                    } label: {
                        Label(ShellStrings.text("Direct pull"), systemImage: "arrow.down.circle")
                    }
                    .disabled(!canSync || !row.hasSwitchSave)
                }
                if actions.onExecuteSwitchManualAction != nil || actions.onPushLocalToSwitch != nil {
                    Button {
                        pendingDirect = PendingDirect(
                            request: SwitchManualActionRequest.freeze(kind: .directPushToSwitch, from: row)
                        )
                    } label: {
                        Label(ShellStrings.text("Direct push"), systemImage: "arrow.up.circle")
                    }
                    .disabled(!canSync)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel(ShellStrings.text("More actions"))
    }

    private func runDirect(_ req: PendingDirect) {
        runFrozenRequest(req.request)
    }

    private func runFrozenRequest(_ request: SwitchManualActionRequest) {
        busyDeviceID = request.deviceID
        statusMessage = nil
        Task {
            let outcome: SwitchSyncActionOutcome
            if let execute = actions.onExecuteSwitchManualAction {
                outcome = await execute(gameID, request)
            } else {
                switch request.kind {
                case .directPullFromSwitch:
                    outcome = await actions.onPullSwitchToLocal?(gameID, request.deviceID) ?? .failed("")
                case .directPushToSwitch:
                    outcome = await actions.onPushLocalToSwitch?(gameID, request.deviceID) ?? .failed("")
                case .relaySwitchToCloud:
                    outcome = await actions.onRelaySyncSwitchWithCloud?(
                        gameID, request.deviceID, true, request.expectedCloudHash, request.expectedSwitchHash
                    ) ?? .failed("")
                case .relayCloudToSwitch:
                    outcome = await actions.onRelaySyncSwitchWithCloud?(
                        gameID, request.deviceID, false, request.expectedCloudHash, request.expectedSwitchHash
                    ) ?? .failed("")
                }
            }
            busyDeviceID = nil
            handleOutcome(outcome, sourceRequest: request)
        }
    }

    private func handleOutcome(_ outcome: SwitchSyncActionOutcome, sourceRequest: SwitchManualActionRequest) {
        switch outcome {
        case .succeeded(let msg), .failed(let msg):
            statusMessage = msg
        case .conflict(let cloudHash, let switchHash):
            var toCloud = sourceRequest
            toCloud.kind = .relaySwitchToCloud
            toCloud.expectedCloudHash = cloudHash
            toCloud.expectedSwitchHash = switchHash
            var toSwitch = sourceRequest
            toSwitch.kind = .relayCloudToSwitch
            toSwitch.expectedCloudHash = cloudHash
            toSwitch.expectedSwitchHash = switchHash
            pendingConflict = PendingConflict(
                deviceID: sourceRequest.deviceID,
                deviceName: sourceRequest.deviceName,
                hasSwitchSave: !(switchHash ?? "").isEmpty,
                hasCloudSave: !(cloudHash ?? "").isEmpty,
                switchToCloudRequest: toCloud,
                cloudToSwitchRequest: toSwitch
            )
        }
    }
}
