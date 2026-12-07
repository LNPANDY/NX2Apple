import SwiftUI
import NXCore
import NXModel

/// Settings, "Controls": the key layout, the merge of all controllers into player 1, the keyboard player mode, the controllers list and the console prompt.
/// It observes no store: the layout's numbers and switches come from the app as values and bindings.
package struct ControlsCard: View {
    let controlChanges: Int
    let padMerge: Binding<Bool>   // "All controllers are player 1" (ControlLayout.padMerge)
    let keyboardMode: Binding<KeyboardPlayerMode>   // Global DM_KBD_PLAYER mode (ControlLayout.keyboardPlayerMode)
    let inputMonitoringGranted: Bool
    let consolePrompt: Binding<Bool>
    let startInConsole: Binding<Bool>   // "Start in console mode" (#336)
    let onOpenControls: () -> Void
    let onOpenControllers: () -> Void   // the Controllers sheet (the console mode's list, with the player-mode setting)
    let onOpenInputMonitoring: (() -> Void)?
    let onOpenHomeSettings: (() -> Void)?   // the system's Home button settings (#336): nil before macOS 27, where the Home button cannot quit a game
    @EnvironmentObject var loc: Localizer

    package init(controlChanges: Int, padMerge: Binding<Bool>, keyboardMode: Binding<KeyboardPlayerMode> = .constant(.shared),
                 inputMonitoringGranted: Bool = true, consolePrompt: Binding<Bool>,
                 startInConsole: Binding<Bool>, onOpenControls: @escaping () -> Void, onOpenControllers: @escaping () -> Void,
                 onOpenInputMonitoring: (() -> Void)? = nil, onOpenHomeSettings: (() -> Void)? = nil) {
        self.controlChanges = controlChanges
        self.padMerge = padMerge
        self.keyboardMode = keyboardMode
        self.inputMonitoringGranted = inputMonitoringGranted
        self.consolePrompt = consolePrompt
        self.startInConsole = startInConsole
        self.onOpenControls = onOpenControls
        self.onOpenControllers = onOpenControllers
        self.onOpenInputMonitoring = onOpenInputMonitoring
        self.onOpenHomeSettings = onOpenHomeSettings
    }

    private var keyboardModeOptions: [(value: String, label: String)] {
        KeyboardPlayerMode.allCases.map { ($0.rawValue, loc.t($0.labelKey)) }
    }

    private var keyboardModeDetail: String {
        padMerge.wrappedValue ? loc.t("controls.kbdMode.mergeOverride") : loc.t(keyboardMode.wrappedValue.noteKey)
    }

    private var keyboardModeMessage: DSRowMessage? {
        guard !padMerge.wrappedValue, keyboardMode.wrappedValue == .perKeyboard, inputMonitoringGranted else { return nil }
        return .success(loc.t("controls.kbdMode.inputMonitoringGranted"))
    }

    private var showsInputMonitoringPrompt: Bool {
        !padMerge.wrappedValue && keyboardMode.wrappedValue == .perKeyboard && !inputMonitoringGranted
    }

    private func cycleKeyboardMode(_ by: Int) {
        let all = KeyboardPlayerMode.allCases
        let at = all.firstIndex(of: keyboardMode.wrappedValue) ?? 0
        keyboardMode.wrappedValue = all[(at + by + all.count) % all.count]
    }

    package var body: some View {
        CardGroup(loc.t("settings.controllerGroup"), footnote: loc.t("controls.settingsHint")) {
            CardRow(loc.t("controls.row"), detail: controlChanges == 0 ? loc.t("controls.defaultLayout") : String(format: loc.t("controls.changes"), controlChanges)) {
                Button(loc.t("controls.customize"), action: onOpenControls)
                    .padTarget("set.controls", scope: "main") { onOpenControls() }
            }
            CardDivider()
            CardRow(loc.t("console.controllers"), detail: loc.t("console.controllersRowNote")) {
                Button(loc.t("console.controllersOpen"), action: onOpenControllers)
                    .padTarget("set.controllers", scope: "main") { onOpenControllers() }
            }
            CardDivider()
            CardRow(loc.t("console.mergeAll"), info: ("set.padMerge.help", loc.t("console.mergeNote"))) {
                Toggle(loc.t("console.mergeAll"), isOn: padMerge).labelsHidden().toggleStyle(LauncherSwitchStyle())
                    .padTarget("set.padMerge", scope: "main") { padMerge.wrappedValue.toggle() }
            }
            CardDivider()
            CardRow(loc.t("controls.kbdMode"), detail: keyboardModeDetail, message: keyboardModeMessage) {
                LauncherSegmented(options: keyboardModeOptions, selection: keyboardMode.wrappedValue.rawValue) { raw in
                    keyboardMode.wrappedValue = KeyboardPlayerMode.from(stored: raw)
                }
                .compactFrame(minWidth: DS.Control.columnWidth)
                .disabled(padMerge.wrappedValue)
                .accessibilityLabel(loc.t("controls.kbdMode"))
                .padTarget("set.kbdMode", scope: "main", enabled: !padMerge.wrappedValue,
                           activate: { cycleKeyboardMode(1) }, adjust: { cycleKeyboardMode($0) })
            }
            if showsInputMonitoringPrompt {
                CardDivider()
                CardRow(loc.t("controls.kbdMode.inputMonitoringTitle"),
                        detail: loc.t("controls.kbdMode.inputMonitoringNeeded"),
                        dot: DS.Color.statusWarning) {
                    if let onOpenInputMonitoring {
                        Button(loc.t("controls.kbdMode.openSettings"), action: onOpenInputMonitoring)
                            .padTarget("set.inputMonitoring", scope: "main") { onOpenInputMonitoring() }
                    }
                }
            }
        }
        CardGroup(loc.t("settings.consoleGroup")) {
            CardRow(loc.t("console.promptSetting"), info: ("set.consolePrompt.help", loc.t("console.promptSettingNote"))) {
                Toggle(loc.t("console.promptSetting"), isOn: consolePrompt).labelsHidden().toggleStyle(LauncherSwitchStyle())
                    .padTarget("set.consolePrompt", scope: "main") { consolePrompt.wrappedValue.toggle() }
            }
            CardDivider()
            CardRow(loc.t("console.startInConsole"), info: ("set.consoleStart.help", loc.t("console.startInConsoleNote"))) {
                Toggle(loc.t("console.startInConsole"), isOn: startInConsole).labelsHidden().toggleStyle(LauncherSwitchStyle())
                    .padTarget("set.consoleStart", scope: "main") { startInConsole.wrappedValue.toggle() }
            }
            CardDivider()
            CardRow(loc.t("controls.homeQuit"), detail: onOpenHomeSettings == nil ? loc.t("controls.homeQuitOld") : "", info: onOpenHomeSettings == nil ? nil : ("set.homeQuit.help", loc.t("controls.homeQuitNote"))) {
                if let onOpenHomeSettings {
                    Button(loc.t("console.homeHint.open"), action: onOpenHomeSettings)
                        .padTarget("set.homeQuit", scope: "main") { onOpenHomeSettings() }
                }
            }
        }
    }
}
