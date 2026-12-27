import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher
import SwitchSaveSync

/// Settings > Library: minimal Apple HIG list card for multiple Switch consoles.
/// - Manual ID/key entry and copy UI are removed, keeping paired devices (online, rename, update, remove), nearby discovery (WarpPoint 6-digit pair), and rescan.
struct SwitchDevicesSettingsCard: View {
    @ObservedObject var store: SwitchSyncStore
    var highlightedRepair: Binding<SwitchRepairRequest?> = .constant(nil)
    var chooseFolder: (URL?) -> URL? = CloudSavesCard.openPanel
    var chooseSaveZip: (String) -> URL? = GameSavesSection.saveZipPanel
    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var pad: PadFocus

    @State private var showPairWizard = false
    @State private var wizardInitialTarget: DiscoveredSwitch?
    @State private var renamingDevice: SwitchDeviceRecord?
    @State private var renameDraft = ""

    private var nearbySwitches: [DiscoveredSwitch] {
        store.nearbyDiscoveredSwitches
    }

    var body: some View {
        CardGroup(loc.t("switchSync.settingsGroup"), footnote: loc.t("switchSync.settingsNote")) {
            CardRow(loc.t("switchSync.sectionTitle"), detail: headerDetail, dot: anyOnline ? LauncherPalette.ready : LauncherPalette.unbuilt) {
                Button(loc.t(store.discovering ? "switchSync.scanning" : "switchSync.scan")) {
                    _ = store.discoverNow(timeout: 1.5)
                }
                .disabled(store.discovering)
                .padTarget("switch.scan", scope: "main", enabled: !store.discovering) { _ = store.discoverNow(timeout: 1.5) }
                Button(loc.t("switchSync.pairNew")) {
                    wizardInitialTarget = nil
                    showPairWizard = true
                }
                .padTarget("switch.add", scope: "main") {
                    wizardInitialTarget = nil
                    showPairWizard = true
                }
            }

            if store.devices.isEmpty {
                CardDivider()
                CardRow(loc.t("switchSync.noDevices"), detail: loc.t("switchSync.noDevicesDetail"), dot: LauncherPalette.unbuilt) {
                    EmptyView()
                }
            } else {
                ForEach(store.devices) { dev in
                    CardDivider()
                    deviceRow(dev)
                        .id("switch.row.\(dev.deviceID.lowercased())")
                }
            }

            if !nearbySwitches.isEmpty {
                CardDivider()
                nearbySectionHeader
                ForEach(nearbySwitches) { found in
                    CardDivider()
                    nearbyRow(found)
                }
            }

            if store.deploying || store.lastDeployMessage != nil {
                CardDivider()
                statusFooterRow
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
        .onAppear {
            if store.onlineByID.isEmpty && !store.discovering {
                _ = store.discoverNow(timeout: 1.5)
            }
        }
        .sheet(isPresented: $showPairWizard) {
            SwitchPairWizardSheet(
                store: store,
                initialTarget: wizardInitialTarget,
                chooseFolder: chooseFolder,
                chooseSaveZip: chooseSaveZip
            )
            .environmentObject(loc)
            .environmentObject(pad)
            .launcherDropdownHost()
        }
        .sheet(item: $renamingDevice) { dev in
            DSScrollingSheet(
                width: 420,
                height: 200,
                title: loc.t("switchSync.renameTitle"),
                message: "\(dev.deviceName) #\(String(dev.deviceID.suffix(4)).uppercased())"
            ) {
                TextField(loc.t("switchSync.deviceNameField"), text: $renameDraft)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
            } leading: {
                EmptyView()
            } buttons: {
                Button(loc.t("saves.cancel")) {
                    renamingDevice = nil
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                DSSheetPrimaryButton(loc.t("switchSync.saveName"), takesReturn: true) {
                    let target = dev.deviceID
                    let next = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !next.isEmpty {
                        _ = store.renameDevice(id: target, to: next)
                    }
                    renamingDevice = nil
                }
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .environmentObject(loc)
            .environmentObject(pad)
        }
        .onChange(of: showPairWizard) { open in
            pad.scope = open ? "switchpair" : "main"
            if !open {
                wizardInitialTarget = nil
            }
        }
    }

    private var anyOnline: Bool {
        !store.onlineByID.isEmpty
    }

    private var headerDetail: String {
        let onlineCount = store.devices.filter { store.onlineByID[$0.deviceID.lowercased()] != nil }.count
        if store.devices.isEmpty { return loc.t("switchSync.noDevices") }
        return "\(onlineCount)/\(store.devices.count) \(loc.t("switchSync.online"))"
    }

    private var nearbySectionHeader: some View {
        HStack {
            Text(loc.t("switchSync.nearbySwitches"))
                .font(DS.Font.footnote)
                .foregroundStyle(DS.Color.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private func nearbyRow(_ found: DiscoveredSwitch) -> some View {
        CardRow(
            "\(found.deviceName) #\(String(found.deviceID.suffix(4)).uppercased())",
            detail: "\(found.model) · \(found.host)",
            dot: LauncherPalette.building
        ) {
            Button(loc.t("switchSync.pairAction")) {
                wizardInitialTarget = found
                showPairWizard = true
            }
        }
    }

    private func isRemovalBlocked(for lowerID: String) -> Bool {
        store.deploying && (store.deployingDeviceID == nil || store.deployingDeviceID == lowerID)
    }

    private func repairGuidanceText(for reason: SwitchAuthFailureReason) -> String {
        switch reason {
        case .deviceIDMismatch:
            return loc.t("switchSync.repairGuide.deviceMismatch")
        case .missingLinkKey:
            return loc.t("switchSync.repairGuide.missingKey")
        case .keyMismatch, .serverProofMismatch:
            return loc.t("switchSync.repairGuide.keyMismatch")
        }
    }

    private func deviceRow(_ dev: SwitchDeviceRecord) -> some View {
        let lowerID = dev.deviceID.lowercased()
        let online = store.onlineByID[lowerID]
        let authErr = store.authFailureMessageByID[lowerID]
        let shortID = String(dev.deviceID.suffix(4)).uppercased()
        let hostText = online?.host ?? dev.lastHost ?? "-"
        let activeRepair = highlightedRepair.wrappedValue?.deviceID.lowercased() == lowerID ? highlightedRepair.wrappedValue : nil
        let removalBlocked = isRemovalBlocked(for: lowerID)

        let dot: Color
        let stateLabel: String
        if authErr != nil {
            dot = DS.Color.statusError
            stateLabel = "\(loc.t("switchSync.authFailedTag")) · \(hostText)"
        } else if let online {
            if !online.runningTitle.isEmpty {
                dot = LauncherPalette.building
                stateLabel = "\(loc.t("switchSync.gameRunning")) · \(hostText)"
            } else if online.paused {
                dot = LauncherPalette.building
                stateLabel = "\(loc.t("switchSync.paused")) · \(hostText)"
            } else {
                dot = LauncherPalette.ready
                stateLabel = "\(loc.t("switchSync.online")) · \(hostText)"
            }
        } else {
            dot = LauncherPalette.unbuilt
            stateLabel = "\(loc.t("switchSync.offlineShort")) · \(hostText)"
        }

        let overflowOptions: [(value: String, label: String)] = [
            ("rename", loc.t("switchSync.renameAction")),
            ("upgrade", loc.t("switchSync.upgradeModulesMTP")),
            ("syncKey", loc.t("switchSync.syncKeyMenuMTP")),
            ("remove", loc.t("switchSync.removeThisSwitch")),
        ]
        var disabledOptions: Set<String> = store.deploying ? ["upgrade", "syncKey"] : []
        if removalBlocked {
            disabledOptions.insert("remove")
        }

        return VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(spacing: DS.Space.s) {
                Circle().fill(dot).frame(width: 7, height: 7).frame(width: DS.Control.leadingSlot)
                Image(systemName: "gamecontroller")
                    .font(.system(size: 15, weight: .light))
                    .foregroundStyle(DS.Color.symbolDefault)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text("\(dev.deviceName) #\(shortID)")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.textPrimary)
                        .lineLimit(1)
                    Text(stateLabel)
                        .font(DS.Font.callout)
                        .foregroundStyle(authErr != nil ? DS.Color.statusError : DS.Color.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: DS.Space.s)
                HStack(spacing: DS.Space.xs) {
                    DSOverflowMenu(
                        label: loc.t("saves.deviceActions"),
                        options: overflowOptions,
                        padID: "switch.more.\(lowerID)",
                        destructiveValues: ["remove"],
                        disabledValues: disabledOptions,
                        dividerBeforeValues: ["remove"]
                    ) { choice in
                        switch choice {
                        case "rename":
                            renameDraft = dev.deviceName
                            renamingDevice = dev
                        case "upgrade": runMTPUpgrade(for: dev)
                        case "syncKey": _ = store.syncLinkKeyFromSwitchViaMTP(deviceID: dev.deviceID)
                        case "remove":
                            if !removalBlocked {
                                _ = store.removeDevice(id: dev.deviceID, purgeRelay: false)
                            }
                        default: break
                        }
                    }
                    if authErr != nil {
                        Button(loc.t("switchSync.pairAction")) {
                            wizardInitialTarget = online
                            showPairWizard = true
                        }
                        .disabled(store.deploying)
                    }
                }
                .launcherRowControls()
            }

            if let activeRepair {
                HStack(spacing: DS.Space.s) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(DS.Color.statusWarning)
                    Text(repairGuidanceText(for: activeRepair.reason))
                        .font(DS.Font.footnote)
                        .foregroundStyle(DS.Color.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DS.Space.xs)
                    Button(loc.t("switchSync.pairNew")) {
                        wizardInitialTarget = online
                        showPairWizard = true
                    }
                    .controlSize(.small)
                    Button(loc.t("library.ok")) {
                        highlightedRepair.wrappedValue = nil
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(DS.Color.statusWarning.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .padding(.leading, DS.Control.leadingSlot + 8)
                .padding(.trailing, DS.Space.xs)
            }
        }
        .padding(.leading, DS.Space.xs)
        .padding(.trailing, DS.Space.m)
        .padding(.vertical, DS.Space.s)
        .frame(minHeight: 56)
        .background(
            activeRepair != nil ? DS.Color.statusWarning.opacity(0.06) : Color.clear,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .preference(key: DSRowLeadingSlotKey.self, value: true)
    }

    @ViewBuilder
    private var statusFooterRow: some View {
        HStack(spacing: DS.Space.xs) {
            if store.deploying {
                ProgressView().controlSize(.small)
                Text(loc.t("switchSync.deploy.installing"))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
            } else if let msg = store.lastDeployMessage {
                Image(systemName: msg.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(msg.ok ? DS.Color.statusSuccess : CloudSavesCard.attention)
                    .accessibilityHidden(true)
                Text(msg.text)
                    .font(DS.Font.callout)
                    .foregroundStyle(msg.ok ? DS.Color.textSecondary : CloudSavesCard.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func runMTPUpgrade(for dev: SwitchDeviceRecord) {
        guard let artifacts = store.localArtifactsAvailable() else {
            store.lastDeployMessage = (loc.t("switchSync.deploy.missingNsp"), false)
            return
        }
        let opts = SwitchDeployOptions(
            mode: .updateExisting(deviceID: dev.deviceID, overwriteIdentityConfig: false),
            deviceID: dev.deviceID,
            deviceName: dev.deviceName,
            linkKeyHex: dev.linkKeyHex,
            tcpPort: dev.lastPort,
            sysmoduleNSP: artifacts.nsp,
            toolboxJSON: artifacts.toolbox,
            overlayOVL: artifacts.ovl,
            installMissingUltrahand: false,
            localUltrahandPackageRoot: nil
        )
        Task {
            _ = await store.deployViaMTP(options: opts).value
        }
    }
}
