import SwiftUI

/// iOS settings subpage for managing multiple Switches, WarpPoint v2 encrypted 6-digit pairing, hotspot/LAN discovery, and renaming.
/// - B-1: Polling enforces the expires_in_sec deadline and a consecutive failure cap (5).
/// - H-1: Swipe-dismissing the pairing sheet sends PAIR_CANCEL to release the Switch pairing slot.
/// - H-2: Registers requestID before sending the TCP request so dismissing mid-flight still sends PAIR_CANCEL.
/// - Manual device ID/key entry and key copy UI are removed.
struct ShellSwitchSettingsDetailView: View {
    struct ActivePairing: Identifiable, Equatable {
        var id: String { requestID }
        let target: SwitchNearbySummary
        let requestID: String
        let pinCode: String
        let deadline: Date
    }

    struct CancelTarget: Equatable {
        let target: SwitchNearbySummary
        let requestID: String
    }

    struct CloudPullProgress: Equatable {
        let deviceID: String
        let phaseText: String
    }

    static let maxConsecutivePollFailures = 5

    var store: ShellSettingsStore = .current
    let devices: [SwitchDeviceSummary]
    var nearbySwitches: [SwitchNearbySummary] = []
    let actions: ShellActions

    @State private var revision = 0
    @State private var scanning = false
    @State private var pairingStartingID: String?
    @State private var activePairing: ActivePairing?
    @State private var inFlightCancelTarget: CancelTarget?
    @State private var pairingResolvedOrCancelled = false
    @State private var pairingTask: Task<Void, Never>?
    @State private var statusMessage: String?
    @State private var cloudPullProgress: CloudPullProgress?
    @State private var cloudPullStatusMessage: String?
    @State private var pendingCloudPull: SwitchCloudPullPlan?
    @State private var cloudPullResultAlert: String?
    @State private var renamingDevice: SwitchDeviceSummary?
    @State private var renameDraft = ""

    var body: some View {
        let _ = revision
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { store.autoSyncSwitchOnForeground },
                    set: { on in
                        store.storeAutoSyncSwitchOnForeground(on)
                        actions.onAutoSyncSwitchChanged?(on)
                        revision += 1
                    }
                )) {
                    Label(ShellStrings.text("Auto-sync on return"), systemImage: "arrow.triangle.2.circlepath")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .toggleStyle(NativeCreamToggleStyle())
                .accessibilityIdentifier("switchSettings.autoSync")
            } footer: {
                Text(ShellStrings.text("Automatically syncs single-sided changes between Switch and iCloud when returning to the app. Conflicts always wait for your choice."))
            }

            Section {
                if devices.isEmpty {
                    Text(ShellStrings.text("No Switch consoles paired yet"))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(devices) { dev in
                        pairedRow(dev)
                    }
                }
            } header: {
                Text(ShellStrings.text("Paired consoles"))
            } footer: {
                if let cloudPullStatusMessage {
                    Text(verbatim: cloudPullStatusMessage)
                } else if !devices.isEmpty && actions.onPreviewPullCloudToSwitch != nil && actions.onExecutePullCloudToSwitch != nil {
                    Text(ShellStrings.text("Pull iCloud Saves copies differing iCloud saves to overwrite matching Switch saves. Existing Switch saves are backed up locally first."))
                }
            }

            Section {
                if actions.onDiscoverSwitches != nil {
                    Button {
                        Task {
                            scanning = true
                            statusMessage = nil
                            await actions.onDiscoverSwitches?()
                            scanning = false
                        }
                    } label: {
                        HStack {
                            Label(
                                ShellStrings.text(scanning ? "Scanning LAN and Hotspot…" : "Scan LAN and Hotspot"),
                                systemImage: "wifi"
                            )
                            .labelStyle(SettingsRowLabelStyle())
                            if scanning {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(scanning)
                }

                if nearbySwitches.isEmpty {
                    Text(ShellStrings.text("No nearby Switch consoles found"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(nearbySwitches) { found in
                        nearbyRow(found)
                    }
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(ShellStrings.text("Nearby consoles"))
            } footer: {
                Text(ShellStrings.text("Keep your Switch and iPhone on the same Wi-Fi or Personal Hotspot. Tap Pair, then confirm the matching 6-digit code on your Switch."))
            }
        }
        .formStyle(.grouped)
        .labelStyle(SettingsRowLabelStyle())
        .scrollContentBackground(.hidden)
        .background(ShellPalette.background)
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .navigationTitle(ShellStrings.text("Nintendo Switch"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            revision += 1
        }
        .task {
            await actions.onSyncSwitchDevices?()
            if actions.onDiscoverSwitches != nil {
                scanning = true
                await actions.onDiscoverSwitches?()
                scanning = false
            }
        }
        .onDisappear {
            cancelPairing()
        }
        .sheet(item: $activePairing, onDismiss: {
            // H-1: Always send PAIR_CANCEL on swipe-dismiss or cancel unless pairing already finished, failed, or expired.
            if !pairingResolvedOrCancelled {
                cancelPairing()
            }
        }) { session in
            pairingSheet(session)
        }
        .alert(
            ShellStrings.text("Rename Switch"),
            isPresented: Binding(get: { renamingDevice != nil }, set: { if !$0 { renamingDevice = nil } })
        ) {
            TextField(ShellStrings.text("Device name"), text: $renameDraft)
            Button(ShellStrings.text("Cancel"), role: .cancel) { renamingDevice = nil }
            Button(ShellStrings.text("Save")) {
                guard let dev = renamingDevice else { return }
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                renamingDevice = nil
                guard !trimmed.isEmpty else { return }
                Task {
                    if let err = await actions.onRenameSwitchDevice?(dev.deviceID, trimmed) {
                        statusMessage = err
                    }
                }
            }
        }
        .alert(
            cloudPullConfirmTitle,
            isPresented: Binding(get: { pendingCloudPull != nil }, set: { if !$0 { pendingCloudPull = nil } })
        ) {
            Button(ShellStrings.text("Cancel"), role: .cancel) {
                pendingCloudPull = nil
            }
            Button(ShellStrings.text("Overwrite Saves"), role: .destructive) {
                guard let plan = pendingCloudPull else { return }
                pendingCloudPull = nil
                executeCloudPull(plan)
            }
        } message: {
            Text(verbatim: cloudPullConfirmMessage)
        }
        .alert(
            ShellStrings.text("Pull iCloud Saves"),
            isPresented: Binding(get: { cloudPullResultAlert != nil }, set: { if !$0 { cloudPullResultAlert = nil } })
        ) {
            Button(ShellStrings.text("Close"), role: .cancel) {
                cloudPullResultAlert = nil
            }
        } message: {
            Text(verbatim: cloudPullResultAlert ?? "")
        }
    }

    private var cloudPullConfirmTitle: String {
        guard let plan = pendingCloudPull else { return ShellStrings.text("Pull iCloud Saves") }
        return ShellStrings.text("Pull iCloud saves to \(plan.deviceName)?")
    }

    private var cloudPullConfirmMessage: String {
        guard let plan = pendingCloudPull else { return "" }
        let saveCount = plan.pending.count
        var message = ShellStrings.text("\(saveCount) save(s) will be overwritten on this Switch from iCloud. Existing Switch saves are backed up locally before overwriting.")
        if plan.switchNewerCount > 0 {
            let newerCount = plan.switchNewerCount
            message += " " + ShellStrings.text("\(newerCount) save(s) on this Switch appear newer than iCloud.")
        }
        if plan.upToDateCount > 0 {
            let count = plan.upToDateCount
            message += " " + ShellStrings.text("\(count) already up to date.")
        }
        if !plan.skippedBusyTitles.isEmpty {
            let count = plan.skippedBusyTitles.count
            message += " " + ShellStrings.text("\(count) currently running will be skipped.")
        }
        return message
    }

    private var supportsCloudPullToSwitch: Bool {
        actions.onPreviewPullCloudToSwitch != nil && actions.onExecutePullCloudToSwitch != nil
    }

    private func startCloudPullPreview(for dev: SwitchDeviceSummary) {
        guard let preview = actions.onPreviewPullCloudToSwitch,
              cloudPullProgress == nil else { return }
        cloudPullStatusMessage = nil
        cloudPullProgress = CloudPullProgress(
            deviceID: dev.deviceID,
            phaseText: ShellStrings.text("Checking iCloud saves…")
        )
        Task { @MainActor in
            let result = await preview(dev.deviceID)
            cloudPullProgress = nil
            switch result {
            case .readyToConfirm(let plan):
                pendingCloudPull = plan
            case .upToDate(let message), .noIntersection(let message):
                cloudPullStatusMessage = message
                cloudPullResultAlert = message
            case .failed(let message):
                cloudPullStatusMessage = message
                cloudPullResultAlert = message
            }
        }
    }

    private func executeCloudPull(_ plan: SwitchCloudPullPlan) {
        guard let execute = actions.onExecutePullCloudToSwitch,
              cloudPullProgress == nil else { return }
        let total = plan.pending.count
        let initialStep = 1
        cloudPullProgress = CloudPullProgress(
            deviceID: plan.deviceID,
            phaseText: ShellStrings.text("Updating \(initialStep) of \(total)…")
        )
        Task { @MainActor in
            let result = await execute(plan) { done, count, _ in
                cloudPullProgress = CloudPullProgress(
                    deviceID: plan.deviceID,
                    phaseText: ShellStrings.text("Updating \(done) of \(count)…")
                )
            }
            cloudPullProgress = nil
            cloudPullStatusMessage = result.summaryMessage
            cloudPullResultAlert = result.summaryMessage
        }
    }

    private func pairedRow(_ dev: SwitchDeviceSummary) -> some View {
        let isBusy = !dev.runningTitle.isEmpty
        let dotColor: Color = (isBusy || dev.isPaused) ? .orange : (dev.isOnline ? .green : .gray)
        let stateText: String = {
            if !dev.isOnline { return ShellStrings.text("Offline") }
            if isBusy { return ShellStrings.text("Game running") }
            if dev.isPaused { return ShellStrings.text("Paused") }
            return ShellStrings.text("Online")
        }()
        let activeProgress = cloudPullProgress?.deviceID.lowercased() == dev.deviceID.lowercased()
            ? cloudPullProgress
            : nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(dev.name) #\(dev.shortID)")
                    Text("\(stateText) · \(dev.host ?? "-")")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if actions.onRenameSwitchDevice != nil || actions.onRemoveSwitchDevice != nil {
                    Menu {
                        if actions.onRenameSwitchDevice != nil {
                            Button {
                                renameDraft = dev.name
                                renamingDevice = dev
                            } label: {
                                Label(ShellStrings.text("Rename"), systemImage: "pencil")
                            }
                        }
                        if actions.onRemoveSwitchDevice != nil {
                            Button(role: .destructive) {
                                Task { await actions.onRemoveSwitchDevice?(dev.deviceID) }
                            } label: {
                                Label(ShellStrings.text("Remove"), systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(ShellStrings.text("More actions"))
                }
            }
            if supportsCloudPullToSwitch {
                if let activeProgress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: activeProgress.phaseText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 18)
                } else {
                    Button {
                        startCloudPullPreview(for: dev)
                    } label: {
                        Label(ShellStrings.text("Pull iCloud Saves"), systemImage: "icloud.and.arrow.down")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                    .padding(.leading, 18)
                    .disabled(!dev.isOnline || dev.isPaused || cloudPullProgress != nil)
                    .accessibilityIdentifier("switchSettings.pullCloud.\(dev.deviceID)")
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func nearbyRow(_ found: SwitchNearbySummary) -> some View {
        let isStarting = pairingStartingID == found.deviceID
        return HStack(spacing: 10) {
            Circle()
                .fill(Color.orange)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(found.name) #\(found.shortID)")
                Text("\(found.model) · \(found.host)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isStarting {
                ProgressView().controlSize(.small)
            } else if actions.onStartSwitchPairing != nil {
                Button(ShellStrings.text("Pair")) {
                    startPairing(with: found)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(pairingStartingID != nil || activePairing != nil)
            }
        }
        .padding(.vertical, 2)
    }

    private func pairingSheet(_ session: ActivePairing) -> some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                Text(ShellStrings.text("Confirm on Switch"))
                    .font(.headline)
                Text("\(session.target.name) #\(session.target.shortID)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(Self.formatPinSpaced(session.pinCode))
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .foregroundStyle(ShellPalette.cream)
                    .padding(.vertical, 14)
                    .padding(.horizontal, 28)
                    .background(ShellPalette.cream.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel(session.pinCode)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(ShellStrings.text("Waiting for confirmation on Switch overlay…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(ShellStrings.text("Check that this 6-digit code matches the code shown in NXSaveSync on your Switch, then tap Confirm Pair."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ShellPalette.background)
            .navigationTitle(ShellStrings.text("Pair Switch"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ShellStrings.text("Cancel")) {
                        cancelPairing()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onDisappear {
            if !pairingResolvedOrCancelled {
                cancelPairing()
            }
        }
    }

    static func formatPinSpaced(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        let idx = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<idx]) \(pin[idx...])"
    }

    private func startPairing(with target: SwitchNearbySummary) {
        guard let startAction = actions.onStartSwitchPairing,
              pairingStartingID == nil,
              activePairing == nil else { return }
        statusMessage = nil
        pairingResolvedOrCancelled = false
        pairingStartingID = target.deviceID
        // H-2: Pre-generate requestID and register cancellation before sending the TCP request so mid-flight dismissal still cancels.
        let requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let cancelTarget = CancelTarget(target: target, requestID: requestID)
        inFlightCancelTarget = cancelTarget
        pairingTask = Task { @MainActor in
            let res = await startAction(target, requestID)
            pairingStartingID = nil
            if Task.isCancelled || pairingResolvedOrCancelled {
                await actions.onCancelSwitchPairing?(cancelTarget.target, cancelTarget.requestID)
                return
            }
            switch res {
            case .pending(let confirmedID, let pinCode, let expiresInSec):
                let ttl = TimeInterval(min(max(expiresInSec, 5), 95))
                let session = ActivePairing(
                    target: target,
                    requestID: confirmedID,
                    pinCode: pinCode,
                    deadline: Date().addingTimeInterval(ttl)
                )
                inFlightCancelTarget = CancelTarget(target: target, requestID: confirmedID)
                activePairing = session
                await pollUntilResolved(session)
            case .busy:
                pairingResolvedOrCancelled = true
                inFlightCancelTarget = nil
                statusMessage = ShellStrings.text("This Switch already has a pending pairing request.")
            case .failed(let msg):
                pairingResolvedOrCancelled = true
                inFlightCancelTarget = nil
                statusMessage = msg
            }
        }
    }

    @MainActor
    private func pollUntilResolved(_ session: ActivePairing) async {
        guard let pollAction = actions.onPollSwitchPairing else { return }
        var consecutiveFailures = 0
        while !Task.isCancelled && activePairing?.requestID == session.requestID {
            // B-1: Enforce total deadline instead of spinning indefinitely.
            if Date() >= session.deadline {
                finishPairingState(message: ShellStrings.text("Pairing request expired. Try again."))
                await actions.onCancelSwitchPairing?(session.target, session.requestID)
                return
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, activePairing?.requestID == session.requestID else { return }
            if Date() >= session.deadline {
                finishPairingState(message: ShellStrings.text("Pairing request expired. Try again."))
                await actions.onCancelSwitchPairing?(session.target, session.requestID)
                return
            }
            let res = await pollAction(session.target, session.requestID)
            guard !Task.isCancelled, activePairing?.requestID == session.requestID else { return }
            switch res {
            case .pending:
                consecutiveFailures = 0
                continue
            case .approved(let devName):
                finishPairingState(message: ShellStrings.text("Paired with \(devName)."))
                return
            case .rejected:
                finishPairingState(message: ShellStrings.text("Pairing was rejected on Switch."))
                return
            case .expired:
                finishPairingState(message: ShellStrings.text("Pairing request expired. Try again."))
                return
            case .busy:
                finishPairingState(message: ShellStrings.text("This Switch already has a pending pairing request."))
                return
            case .failed(let msg):
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maxConsecutivePollFailures {
                    finishPairingState(message: msg)
                    return
                }
            }
        }
    }

    private func finishPairingState(message: String?) {
        pairingResolvedOrCancelled = true
        activePairing = nil
        inFlightCancelTarget = nil
        pairingTask = nil
        pairingStartingID = nil
        statusMessage = message
    }

    private func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingStartingID = nil
        let targetToCancel = activePairing.map { CancelTarget(target: $0.target, requestID: $0.requestID) } ?? inFlightCancelTarget
        pairingResolvedOrCancelled = true
        activePairing = nil
        inFlightCancelTarget = nil
        if let targetToCancel {
            Task {
                await actions.onCancelSwitchPairing?(targetToCancel.target, targetToCancel.requestID)
            }
        }
    }
}
