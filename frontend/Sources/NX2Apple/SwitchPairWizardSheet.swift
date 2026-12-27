import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher
import SwitchSaveSync

/// Minimal WarpPoint-style Switch pairing wizard sheet:
/// - Manual device ID/key entry and key copy UI are removed.
/// - Discover -> Pair -> match 6-digit code -> confirm on Switch overlay -> save and close automatically.
/// - Retains MTP / ZIP deployment for first-time Switch setup.
struct SwitchPairWizardSheet: View {
    struct PendingRegistration: Equatable {
        let id: String
        let name: String
        let keyHex: String
        let fromZipExport: Bool
    }

    struct ActivePairingSession: Equatable {
        let target: DiscoveredSwitch
        let state: PairingSessionState
        let deadline: Date
        var requestID: String { state.requestID }
        var pinCode: String { state.pinCode }
    }

    struct CancelTarget: Equatable {
        let target: DiscoveredSwitch
        let requestID: String
    }

    @ObservedObject var store: SwitchSyncStore
    var initialTarget: DiscoveredSwitch? = nil
    var chooseFolder: (URL?) -> URL? = CloudSavesCard.openPanel
    var chooseSaveZip: (String) -> URL? = GameSavesSection.saveZipPanel
    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var focus: PadFocus
    @Environment(\.dismiss) private var dismiss

    @State private var newDeployName = "Nintendo Switch"
    @State private var installMissingUltrahand = false
    @State private var ultrahandFolder: URL?

    @State private var wizardStatus: (text: String, ok: Bool)?
    @State private var pendingRegistrationRetry: PendingRegistration?
    @State private var pairingSession: ActivePairingSession?
    @State private var inFlightCancelTarget: CancelTarget?
    @State private var pairingStarting = false
    @State private var pairingTask: Task<Void, Never>?

    private var nearbySwitches: [DiscoveredSwitch] {
        store.nearbyDiscoveredSwitches
    }

    var body: some View {
        DSScrollingSheet(
            width: 560,
            height: 540,
            title: loc.t("switchSync.pairWizardTitle"),
            message: loc.t("switchSync.pairWizardSubtitle")
        ) {
            if let retry = pendingRegistrationRetry {
                registrationRetryCard(retry)
            }
            if let session = pairingSession {
                activePairingCard(session)
            } else {
                discoveredSection
                firstTimeDeploySection
            }
        } leading: {
            if store.deploying || pairingStarting {
                HStack(spacing: DS.Space.xs) {
                    ProgressView().controlSize(.small)
                    Text(loc.t(pairingStarting ? "switchSync.pairRequesting" : "switchSync.deploy.installing"))
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                }
            } else if let status = wizardStatus {
                Text(status.text)
                    .font(DS.Font.callout)
                    .foregroundStyle(status.ok ? DS.Color.statusSuccess : CloudSavesCard.attention)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            if pairingSession != nil || pairingStarting {
                Button(loc.t("saves.cancel")) {
                    cancelActivePairing()
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
            }
            // M-7: Disable Return-to-close during confirmation so accidental presses do not cancel pairing.
            DSSheetPrimaryButton(loc.t("launch.done"), takesReturn: pairingSession == nil && !pairingStarting) {
                cancelActivePairing()
                dismiss()
            }
            .disabled(store.deploying)
            .padTarget("switchpair.done", scope: "switchpair", focusColor: DS.Color.accentOn, enabled: !store.deploying) {
                if !store.deploying {
                    cancelActivePairing()
                    dismiss()
                }
            }
        }
        .padScope("switchpair", focus)
        .onAppear {
            if !store.devices.isEmpty {
                newDeployName = "Nintendo Switch \(store.devices.count + 1)"
            }
            if let initialTarget {
                startPairing(with: initialTarget)
            } else if !store.discovering {
                _ = store.discoverNow(timeout: 1.5)
            }
        }
        .onDisappear {
            cancelActivePairing()
        }
    }

    private func activePairingCard(_ session: ActivePairingSession) -> some View {
        DSCard {
            VStack(spacing: DS.Space.m) {
                Text(String(format: loc.t("switchSync.pairConfirmPrompt"), session.target.deviceName))
                    .font(DS.Font.headline)
                    .foregroundStyle(DS.Color.textPrimary)
                    .multilineTextAlignment(.center)

                Text(Self.formatPinSpaced(session.pinCode))
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .foregroundStyle(DS.Color.textPrimary)
                    .tracking(2)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 28)
                    .background(LauncherPalette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(session.pinCode)

                HStack(spacing: DS.Space.xs) {
                    ProgressView().controlSize(.small)
                    Text(loc.t("switchSync.pairWaitingOnSwitch"))
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                }

                Text(loc.t("switchSync.pairOverlayHint"))
                    .font(DS.Font.footnote)
                    .foregroundStyle(DS.Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 28)
        }
    }

    private var discoveredSection: some View {
        CardGroup(loc.t("switchSync.nearbySwitches"), footnote: loc.t("switchSync.nearbyFootnote")) {
            CardRow(
                loc.t(store.discovering ? "switchSync.scanning" : "switchSync.scanLAN"),
                detail: nearbySwitches.isEmpty ? loc.t("switchSync.noNearbyFound") : String(format: loc.t("switchSync.nearbyCount"), nearbySwitches.count),
                dot: nearbySwitches.isEmpty ? LauncherPalette.unbuilt : LauncherPalette.ready
            ) {
                Button(loc.t(store.discovering ? "switchSync.scanning" : "switchSync.rescan")) {
                    _ = store.discoverNow(timeout: 1.5)
                }
                .disabled(store.discovering || pairingStarting)
            }

            ForEach(nearbySwitches) { found in
                CardDivider()
                CardRow(
                    "\(found.deviceName) #\(String(found.deviceID.suffix(4)).uppercased())",
                    detail: "\(found.model) · \(found.host)",
                    dot: LauncherPalette.building
                ) {
                    Button(loc.t("switchSync.pairAction")) {
                        startPairing(with: found)
                    }
                    .disabled(pairingStarting)
                }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func registrationRetryCard(_ retry: PendingRegistration) -> some View {
        DSCard {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("switchSync.registerFailedRetryTitle"))
                    .font(DS.Font.headline)
                    .foregroundStyle(CloudSavesCard.attention)
                Text(String(format: loc.t("switchSync.registerFailedRetryNote"), retry.name, String(retry.id.suffix(4)).uppercased()))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DS.Space.s) {
                    Button(loc.t("switchSync.retrySaveRegistration")) {
                        let ok = store.addOrUpdateDevice(
                            deviceID: retry.id,
                            deviceName: retry.name,
                            linkKeyHex: retry.keyHex,
                            host: nil
                        )
                        if ok {
                            pendingRegistrationRetry = nil
                            wizardStatus = (
                                retry.fromZipExport
                                    ? loc.t("switchSync.deploy.zipRegisteredPendingVerify")
                                    : loc.t("switchSync.registerSavedOK"),
                                true
                            )
                        } else {
                            wizardStatus = (loc.t("switchSync.registerFailedShort"), false)
                        }
                    }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                }
            }
            .padding(DS.Space.m)
        }
    }

    private var firstTimeDeploySection: some View {
        CardGroup(loc.t("switchSync.deploy.title"), footnote: loc.t("switchSync.deploy.detail")) {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                HStack(spacing: DS.Space.s) {
                    Text(loc.t("switchSync.deviceNameField"))
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                    TextField(loc.t("switchSync.deviceNameField"), text: $newDeployName)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: DS.Space.s) {
                    Toggle(loc.t("switchSync.deploy.installUltrahand"), isOn: $installMissingUltrahand)
                        .toggleStyle(.checkbox)
                        .font(DS.Font.callout)
                    if installMissingUltrahand {
                        Button(loc.t("switchSync.deploy.chooseUltrahand")) {
                            if let picked = chooseFolder(ultrahandFolder) {
                                ultrahandFolder = picked
                            }
                        }
                        if let ultrahandFolder {
                            Text(SaveLocationText.shown(ultrahandFolder.path))
                                .font(DS.Font.footnote)
                                .foregroundStyle(DS.Color.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                HStack(spacing: DS.Space.s) {
                    Button(loc.t("switchSync.deploy.mtp")) { runMTPDeployNew() }
                        .disabled(store.deploying)
                    Button(loc.t("switchSync.deploy.exportZip")) { runZipExportNew() }
                        .disabled(store.deploying)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    // MARK: - WarpPoint pairing state machine

    static func formatPinSpaced(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        let idx = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<idx]) \(pin[idx...])"
    }

    static let maxConsecutivePollFailures = 5

    private func startPairing(with target: DiscoveredSwitch) {
        cancelActivePairing()
        wizardStatus = nil
        pairingStarting = true
        // H-2: Register the cancellation target before opening TCP so closing mid-flight still sends PAIR_CANCEL.
        let requestID = SwitchSyncClient.generatePairingRequestID()
        let cancelTarget = CancelTarget(target: target, requestID: requestID)
        inFlightCancelTarget = cancelTarget
        pairingTask = Task { @MainActor in
            let outcome = await store.requestPairing(for: target, requestID: requestID)
            pairingStarting = false
            if Task.isCancelled {
                let ep = store.currentEndpoint(for: cancelTarget.target.deviceID, fallback: cancelTarget.target)
                store.cancelPairing(host: ep.host, port: ep.port, requestID: cancelTarget.requestID)
                return
            }
            switch outcome {
            case .failed(let err):
                inFlightCancelTarget = nil
                wizardStatus = (SwitchSyncStore.formatError(err, localizer: loc), false)
            case .busy:
                inFlightCancelTarget = nil
                wizardStatus = (loc.t("switchSync.pairBusy"), false)
            case .pending(let session, let expiresInSec):
                let deadline = Date().addingTimeInterval(TimeInterval(expiresInSec))
                pairingSession = ActivePairingSession(target: target, state: session, deadline: deadline)
                await pollUntilResolved(target: target, session: session, deadline: deadline)
            }
        }
    }

    @MainActor
    private func pollUntilResolved(target: DiscoveredSwitch, session: PairingSessionState, deadline: Date) async {
        let requestID = session.requestID
        var consecutiveFailures = 0
        while !Task.isCancelled && pairingSession?.requestID == requestID {
            // B-1: Strictly enforce server expires_in_sec deadline instead of spinning indefinitely.
            if Date() >= deadline {
                pairingSession = nil
                inFlightCancelTarget = nil
                pairingTask = nil
                let ep = store.currentEndpoint(for: target.deviceID, fallback: target)
                store.cancelPairing(host: ep.host, port: ep.port, requestID: requestID)
                wizardStatus = (loc.t("switchSync.pairExpired"), false)
                return
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, pairingSession?.requestID == requestID else { return }
            if Date() >= deadline {
                pairingSession = nil
                inFlightCancelTarget = nil
                pairingTask = nil
                let ep = store.currentEndpoint(for: target.deviceID, fallback: target)
                store.cancelPairing(host: ep.host, port: ep.port, requestID: requestID)
                wizardStatus = (loc.t("switchSync.pairExpired"), false)
                return
            }
            let ep = store.currentEndpoint(for: target.deviceID, fallback: target)
            let res = await store.pollPairingStatus(host: ep.host, port: ep.port, requestID: requestID)
            guard !Task.isCancelled, pairingSession?.requestID == requestID else { return }
            switch res {
            case .failure(let err):
                consecutiveFailures += 1
                if consecutiveFailures >= Self.maxConsecutivePollFailures {
                    pairingSession = nil
                    inFlightCancelTarget = nil
                    pairingTask = nil
                    wizardStatus = (SwitchSyncStore.formatError(err, localizer: loc), false)
                    return
                }
            case .success(let status):
                consecutiveFailures = 0
                switch status.status {
                case "pending":
                    continue
                case "approved":
                    pairingSession = nil
                    inFlightCancelTarget = nil
                    pairingTask = nil
                    switch store.completePairing(response: status, session: session, discovered: target) {
                    case .success:
                        dismiss()
                    case .failure(let err):
                        wizardStatus = (SwitchSyncStore.formatError(err, localizer: loc), false)
                    }
                    return
                case "rejected":
                    pairingSession = nil
                    inFlightCancelTarget = nil
                    pairingTask = nil
                    wizardStatus = (loc.t("switchSync.pairRejected"), false)
                    return
                case "expired":
                    pairingSession = nil
                    inFlightCancelTarget = nil
                    pairingTask = nil
                    wizardStatus = (loc.t("switchSync.pairExpired"), false)
                    return
                case "busy":
                    pairingSession = nil
                    inFlightCancelTarget = nil
                    pairingTask = nil
                    wizardStatus = (loc.t("switchSync.pairBusy"), false)
                    return
                default:
                    continue
                }
            }
        }
    }

    private func cancelActivePairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingStarting = false
        let targetToCancel: CancelTarget? = pairingSession.map { CancelTarget(target: $0.target, requestID: $0.requestID) } ?? inFlightCancelTarget
        pairingSession = nil
        inFlightCancelTarget = nil
        if let cancel = targetToCancel {
            let ep = store.currentEndpoint(for: cancel.target.deviceID, fallback: cancel.target)
            store.cancelPairing(host: ep.host, port: ep.port, requestID: cancel.requestID)
        }
    }

    /// CR-01: Generates a fresh `device_id` and 32-byte `link_key` for each newly paired Switch without reusing existing identities.
    static func buildFreshNewDeviceDeployOptions(
        existingDevices: [SwitchDeviceRecord],
        preferredName: String,
        artifacts: (nsp: URL, toolbox: URL, ovl: URL?),
        installMissingUltrahand: Bool,
        ultrahandFolder: URL?
    ) -> (options: SwitchDeployOptions, registration: (id: String, name: String, keyHex: String)) {
        var freshID = SwitchDeployer.generateRandomDeviceID()
        while existingDevices.contains(where: { $0.deviceID.caseInsensitiveCompare(freshID) == .orderedSame }) {
            freshID = SwitchDeployer.generateRandomDeviceID()
        }
        let freshKey = LinkKey.generateRandom().hexString
        let trimmedName = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String = {
            if !trimmedName.isEmpty && !existingDevices.contains(where: { $0.deviceName == trimmedName }) {
                return trimmedName
            }
            return existingDevices.isEmpty ? "Nintendo Switch" : "Nintendo Switch \(existingDevices.count + 1)"
        }()
        let opts = SwitchDeployOptions(
            mode: .newDevice,
            deviceID: freshID,
            deviceName: resolvedName,
            linkKeyHex: freshKey,
            sysmoduleNSP: artifacts.nsp,
            toolboxJSON: artifacts.toolbox,
            overlayOVL: artifacts.ovl,
            installMissingUltrahand: installMissingUltrahand,
            localUltrahandPackageRoot: ultrahandFolder
        )
        return (opts, (id: freshID, name: resolvedName, keyHex: freshKey))
    }

    /// CODE-12: Registers post-deployment using the exact `Result`, keeping the same identity for retries on failure.
    @MainActor
    static func finalizeProvisioningRegistration(
        store: SwitchSyncStore,
        registration: (id: String, name: String, keyHex: String),
        fromZipExport: Bool
    ) -> PendingRegistration? {
        let ok = store.addOrUpdateDevice(
            deviceID: registration.id,
            deviceName: registration.name,
            linkKeyHex: registration.keyHex,
            host: nil
        )
        if ok { return nil }
        return PendingRegistration(
            id: registration.id,
            name: registration.name,
            keyHex: registration.keyHex,
            fromZipExport: fromZipExport
        )
    }

    private func runMTPDeployNew() {
        guard let artifacts = store.localArtifactsAvailable() else {
            wizardStatus = (loc.t("switchSync.deploy.missingNsp"), false)
            return
        }
        let built = Self.buildFreshNewDeviceDeployOptions(
            existingDevices: store.devices,
            preferredName: newDeployName,
            artifacts: artifacts,
            installMissingUltrahand: installMissingUltrahand,
            ultrahandFolder: ultrahandFolder
        )
        Task {
            let outcome = await store.deployViaMTP(options: built.options).value
            switch outcome {
            case .success(let report):
                let retry = Self.finalizeProvisioningRegistration(
                    store: store,
                    registration: built.registration,
                    fromZipExport: false
                )
                pendingRegistrationRetry = retry
                if retry != nil {
                    wizardStatus = (loc.t("switchSync.registerFailedShort"), false)
                } else {
                    wizardStatus = (String(format: loc.t("switchSync.deploy.done"), report.writtenPaths.count), true)
                }
            case .failure(let err):
                wizardStatus = (SwitchSyncStore.formatError(err, localizer: loc), false)
            }
        }
    }

    private func runZipExportNew() {
        guard let artifacts = store.localArtifactsAvailable() else {
            wizardStatus = (loc.t("switchSync.deploy.missingNsp"), false)
            return
        }
        let built = Self.buildFreshNewDeviceDeployOptions(
            existingDevices: store.devices,
            preferredName: newDeployName,
            artifacts: artifacts,
            installMissingUltrahand: installMissingUltrahand,
            ultrahandFolder: ultrahandFolder
        )
        guard let url = chooseSaveZip("NXSaveSync-SD.zip") else { return }
        Task {
            let outcome = await store.exportDeployZip(options: built.options, to: url).value
            switch outcome {
            case .success(let files):
                let retry = Self.finalizeProvisioningRegistration(
                    store: store,
                    registration: built.registration,
                    fromZipExport: true
                )
                pendingRegistrationRetry = retry
                if retry != nil {
                    wizardStatus = (loc.t("switchSync.registerFailedShort"), false)
                } else {
                    wizardStatus = (String(format: loc.t("switchSync.deploy.zipDonePendingVerify"), files.count, url.lastPathComponent), true)
                }
            case .failure(let err):
                wizardStatus = (SwitchSyncStore.formatError(err, localizer: loc), false)
            }
        }
    }
}
