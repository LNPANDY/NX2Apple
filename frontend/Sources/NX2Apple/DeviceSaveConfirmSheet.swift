import SwiftUI
import NXCore
import NXLauncher
import NXModel

/// PLAN-04: Unified secondary confirmation sheet before overwriting any device, mounted on the stable root of `SavesView` and `LaunchOptionsView`.
/// - Dedicated gamepad scope (`"saveconfirm"`), default focus on Cancel, Esc and Return cancel to prevent accidental overwrites.
/// - Displays source/target device and timestamp, actual backup directory path, and Apple direct-transfer limitations.
/// - Passes the immutable CODE-01 authorization object to the service layer for re-verification inside the shared save lock.
struct DeviceSaveConfirmSheet: View {
    let confirmation: DeviceSavePendingConfirmation
    let cancel: () -> Void
    let confirm: () -> Void

    @EnvironmentObject private var loc: Localizer
    @EnvironmentObject private var pad: PadFocus

    var body: some View {
        LauncherConfirmSheet(
            title: confirmation.title,
            subtitle: "",
            note: noteText,
            cancelTitle: loc.t("saves.cancel"),
            confirmTitle: confirmation.confirmTitle,
            destructive: confirmation.destructive,
            scope: "saveconfirm",
            cancel: cancel,
            confirm: confirm
        ) {
            DSCard {
                VStack(alignment: .leading, spacing: DS.Space.s) {
                    detailRow(
                        label: loc.t("saves.confirm.source"),
                        value: "\(confirmation.sourceLabel) · \(confirmation.sourceTimeText)"
                    )
                    CardDivider()
                    detailRow(
                        label: loc.t("saves.confirm.target"),
                        value: "\(confirmation.targetLabel) · \(confirmation.targetTimeText)"
                    )
                    CardDivider()
                    detailRow(
                        label: loc.t("saves.confirm.backupDir"),
                        value: confirmation.backupPathText
                    )
                }
                .padding(.vertical, DS.Space.xs)
            }
        }
        .onAppear {
            pad.scope = "saveconfirm"
            if pad.visible {
                pad.focused = "saveconfirm.cancel"
            }
        }
    }

    private var noteText: String {
        var parts = [loc.t("saves.confirm.lockNote")]
        if let extra = confirmation.extraNotice, !extra.isEmpty {
            parts.append(extra)
        }
        return parts.joined(separator: "\n")
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.m) {
            Text(label)
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.Space.m)
        .padding(.vertical, DS.Space.xs)
    }
}

/// Unified "Actions" dropdown menu button using the global `LauncherDropdownHost` to escape scroll clipping.
struct DeviceActionPullDownButton: View {
    let title: String
    let items: [DeviceActionMenuItem]
    let padID: String
    let padScope: String
    let choose: (String) -> Void

    @Environment(\.launcherDropdownHost) private var dropdowns
    @EnvironmentObject private var pad: PadFocus
    @State private var menuID = UUID()

    private var isOpen: Bool { dropdowns?.request?.id == menuID }
    private var hasAnyEnabled: Bool { items.contains { !$0.disabled } }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .center, spacing: 5) {
                Text(title)
                    .font(DS.Font.bodyStrong)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
        .disabled(!hasAnyEnabled)
        .accessibilityLabel(title)
        .anchorPreference(key: LauncherDropdownAnchorKey.self, value: .bounds) { [menuID: $0] }
        .padTarget(padID, scope: padScope, enabled: hasAnyEnabled) {
            if hasAnyEnabled { open() }
        }
    }

    private func open() {
        let options = items.map { (value: $0.value, label: $0.label) }
        let disabled = Set(items.filter(\.disabled).map(\.value))
        let destructive = Set(items.filter(\.destructive).map(\.value))
        let dividers = Set(items.filter(\.dividerBefore).map(\.value))
        dropdowns?.request = LauncherDropdownRequest(
            id: menuID,
            options: options,
            selection: "",
            label: title,
            destructiveValues: destructive,
            disabledValues: disabled,
            dividerBeforeValues: dividers
        ) { value in
            dropdowns?.close()
            pad.scope = padScope
            choose(value)
        }
    }
}

/// Embedded unified device saves section inside Launch Options -> Saves, aligned with `SavesView`.
struct LaunchOptionsDeviceSavesCard: View {
    @ObservedObject var m: BuildStore
    let game: LibraryGame
    @ObservedObject var saveSettings: SaveSettingsStore
    var players: PlayerProfileStore? = nil
    var switchSync: SwitchSyncStore? = nil
    @Binding var pendingConfirmation: DeviceSavePendingConfirmation?
    @Binding var confirmedAction: DeviceSavePendingConfirmation?
    var onRepairSwitch: ((SwitchRepairRequest) -> Void)? = nil
    var devicectl: DeviceControl? = nil
    var listDevices: (() -> [AppleDevice])? = nil

    @StateObject private var model: SavesModel
    @State private var busy = false

    init(
        m: BuildStore,
        game: LibraryGame,
        saveSettings: SaveSettingsStore,
        players: PlayerProfileStore? = nil,
        switchSync: SwitchSyncStore? = nil,
        pendingConfirmation: Binding<DeviceSavePendingConfirmation?>,
        confirmedAction: Binding<DeviceSavePendingConfirmation?>,
        onRepairSwitch: ((SwitchRepairRequest) -> Void)? = nil,
        devicectl: DeviceControl? = nil,
        listDevices: (() -> [AppleDevice])? = nil,
        support: URL? = nil,
        timeout: TimeInterval = 30
    ) {
        self.m = m
        self.game = game
        self.saveSettings = saveSettings
        self.players = players
        self.switchSync = switchSync
        self._pendingConfirmation = pendingConfirmation
        self._confirmedAction = confirmedAction
        self.onRepairSwitch = onRepairSwitch
        self.devicectl = devicectl
        self.listDevices = listDevices
        let override = saveSettings.game(game.titleID)
        let appEngine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
        let mac = support.map {
            SaveTransfer.macSave(titleID: game.titleID, appPath: game.appPath, global: saveSettings.global, game: override, support: $0, engine: appEngine)
        } ?? SaveTransfer.macSave(titleID: game.titleID, appPath: game.appPath, global: saveSettings.global, game: override, engine: appEngine)
        let activePlayer = players?.active
        let isDm = appEngine is DmSaveEngine
        let slotVal = isDm ? (activePlayer?.effectiveSlot ?? 1) : 1
        let effectiveMacSave = isDm && activePlayer != nil ? activePlayer!.saveFolder(base: mac.save, engine: appEngine) : mac.save
        let control = devicectl ?? .xcrun(m.devices.xcrun, runner: m.runner)
        let template = SaveTransfer(titleID: game.titleID, macSave: effectiveMacSave, legacySave: slotVal == 1 ? mac.legacy : nil, device: "", bundle: "", devicectl: control, userSlot: slotVal)
        let known = m.devices.devices
        let xcrun = m.devices.xcrun
        let runner = m.runner
        let list: () -> [AppleDevice] = listDevices ?? (devicectl == nil ? { DeviceTools.devices(xcrun: xcrun, timeout: 10, runner: runner) } : { known })
        let key = "saveTransfer.device." + game.titleID
        _model = StateObject(wrappedValue: SavesModel(
            template: template,
            name: game.name,
            recordedBundle: NSDictionary(contentsOfFile: game.iosAppPath + "/Info.plist")?["CFBundleIdentifier"] as? String,
            recordedDevice: game.installedDevice,
            installTarget: m.devices.installDevice,
            remembered: UserDefaults.standard.string(forKey: key) ?? "",
            rememberChoice: { UserDefaults.standard.set($0, forKey: key) },
            listDevices: list,
            timeout: timeout
        ))
    }

    var body: some View {
        SaveDeviceTransferSection(
            game: game,
            model: model,
            saveSettings: saveSettings,
            players: players,
            switchSync: switchSync,
            pendingConfirmation: $pendingConfirmation,
            confirmedAction: $confirmedAction,
            busy: $busy,
            padScope: "launch",
            showSectionHeader: true,
            showDeviceNoteInline: true,
            shortPath: m.shortPath,
            onRepairSwitch: onRepairSwitch
        )
        .onAppear { model.begin() }
        .onDisappear { model.invalidate() }
        .onChange(of: game.titleID) { _ in
            pendingConfirmation = nil
            busy = false
        }
    }
}
