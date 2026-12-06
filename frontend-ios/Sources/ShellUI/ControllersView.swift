import SwiftUI

/// Connected controllers with their player and battery, and the buttons the shell listens to.
public struct ControllersView: View {
    @Environment(\.shellOpenPadMapping) private var openMapping
    @Environment(\.shellOpenKeyMapping) private var openKeyMapping
    @Environment(\.shellOpenButtonTest) private var openTest
    @Environment(\.shellNativeBars) private var nativeBars
    /// The ID the shell's own button mapping goes by where a game's ID would.
    public static let mappingID = "global-pad"
    public var padMap: PadMap
    public var keyMap: KeyMap
    public var padMerge: Bool
    public var onPadMergeChange: (Bool) -> Void
    @Environment(\.shellFocus) private var focus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revision = 0
    public var controllers: [ControllerInfo]
    public var onBack: () -> Void
    public var canOpenHomeButtonSettings: Bool
    public var onOpenHomeButtonSettings: () -> Void
    public var store: ShellSettingsStore
    public init(controllers: [ControllerInfo], onBack: @escaping () -> Void = {}, padMap: PadMap = PadMap(),
                keyMap: KeyMap = KeyMap(),
                padMerge: Bool = false, onPadMergeChange: @escaping (Bool) -> Void = { _ in },
                canOpenHomeButtonSettings: Bool = false, onOpenHomeButtonSettings: @escaping () -> Void = {},
                store: ShellSettingsStore = .current) {
        self.padMap = padMap
        self.keyMap = keyMap
        self.padMerge = padMerge
        self.onPadMergeChange = onPadMergeChange
        self.controllers = controllers
        self.onBack = onBack
        self.canOpenHomeButtonSettings = canOpenHomeButtonSettings
        self.onOpenHomeButtonSettings = onOpenHomeButtonSettings
        self.store = store
    }
    public var body: some View {
        let _ = revision
        ScrollViewReader { proxy in
            Form {
                if !nativeBars {
                    Section {
                        LabeledContent(ShellStrings.text("Controllers")) {
                            Button(action: onBack) { Image(systemName: "xmark") }
                                .accessibilityLabel(ShellStrings.text("Close controllers"))
                                .accessibilityIdentifier("controllers.close")
                                .shellTarget("ctl.close", action: onBack)
                        }
                    }
                }
                Section {
                    if controllers.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Label(ShellStrings.text("No controllers connected"), systemImage: "gamecontroller")
                                .font(.headline)
                            Text(ShellStrings.text("Connect a controller in Bluetooth settings. Touch controls are always available in the library."))
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 8)
                    } else {
                        ForEach(controllers) { controller in
                            ControllerRow(controller: controller)
                        }
                    }
                }
                .id("ctl.top")

                Section {
                    Toggle(isOn: Binding(get: { padMerge }, set: { onPadMergeChange($0) })) {
                        Label(ShellStrings.text("All controllers are player 1"), systemImage: "arrow.triangle.merge")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .toggleStyle(NativeCreamToggleStyle())
                    .accessibilityIdentifier("controllers.padMerge")
                    .shellTarget("ctl.merge") { onPadMergeChange(!padMerge) }
                } footer: {
                    Text(ShellStrings.text("Lets every connected controller and touch controls drive player 1 together."))
                }

                Section {
                    Button { openMapping?(Self.mappingID) } label: {
                        actionLabel(ShellStrings.text("Button mapping"),
                                    note: ShellStrings.text("What each button sends in games."),
                                    symbol: "arrow.triangle.swap",
                                    value: PadMappingRows.summary(PadMappingRows.global(padMap), game: false))
                    }
                    .accessibilityIdentifier("padMapping.open")
                    .shellTarget("ctl.mapping") { openMapping?(Self.mappingID) }
                    Button { openKeyMapping?(Self.mappingID) } label: {
                        actionLabel(ShellStrings.text("Keyboard mapping"),
                                    note: ShellStrings.text("What each keyboard key sends in games."),
                                    symbol: "keyboard",
                                    value: KeyMappingRows.summary(KeyMappingRows.global(keyMap)))
                    }
                    .accessibilityIdentifier("keyMapping.open")
                    .shellTarget("ctl.keyMapping") { openKeyMapping?(Self.mappingID) }
                    Button { openTest?() } label: {
                        actionLabel(ShellStrings.text("Button test"),
                                    note: ShellStrings.text("See each button light up as you press it."),
                                    symbol: "checkmark.circle")
                    }
                    .accessibilityIdentifier("buttonTest.open")
                    .shellTarget("ctl.test") { openTest?() }
                } header: {
                    Text(ShellStrings.text("Buttons"))
                }

                Section {
                    Picker(selection: Binding(get: { store.stickDeadzoneLeft }, set: { store.storeStickDeadzoneLeft($0); revision += 1 })) {
                        ForEach(ShellSettingsStore.stickDeadzoneOptions, id: \.self) { option in
                            Text(deadzoneLabel(option)).tag(option)
                        }
                    } label: {
                        Label(ShellStrings.text("Left stick deadzone"), systemImage: "l.joystick")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .accessibilityIdentifier("controllers.deadzoneLeft")

                    Picker(selection: Binding(get: { store.stickDeadzoneRight }, set: { store.storeStickDeadzoneRight($0); revision += 1 })) {
                        ForEach(ShellSettingsStore.stickDeadzoneOptions, id: \.self) { option in
                            Text(deadzoneLabel(option)).tag(option)
                        }
                    } label: {
                        Label(ShellStrings.text("Right stick deadzone"), systemImage: "r.joystick")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .accessibilityIdentifier("controllers.deadzoneRight")

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(ShellStrings.text("Rumble strength"), systemImage: "waveform.path")
                                .labelStyle(SettingsRowLabelStyle())
                            Spacer()
                            Text(rumbleLabel(store.rumbleGain))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(get: { store.rumbleGain }, set: { store.storeRumbleGain($0); revision += 1 }),
                            in: ShellSettingsStore.rumbleGainRange,
                            step: 0.5
                        )
                        .accessibilityIdentifier("controllers.rumbleGain")
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text(ShellStrings.text("Sticks and rumble"))
                } footer: {
                    Text(ShellStrings.text("Used by games that have no choice of their own."))
                }

                TouchControlsSection(
                    store: store,
                    cardAccessibilityPrefix: "controllers.touchCard",
                    cardTargetPrefix: "ctl.touchCard",
                    arrangeAccessibilityID: "controllers.touchLayout",
                    arrangeTargetID: "ctl.touchLayout"
                )

                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        hint(Image(systemName: "dpad"), ShellStrings.text("Move between controls"))
                        hint(ButtonGlyph(role: .activate), ShellStrings.text("Select"))
                        hint(ButtonGlyph(role: .back), ShellStrings.text("Back"))
                        hint(ButtonGlyph(role: .settings), ShellStrings.text("Game settings"))
                        hint(ButtonGlyph(role: .controllers), ShellStrings.text("Controllers"))
                        hint(ButtonGlyph(role: .shellSettings), ShellStrings.text("Settings"))
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } header: {
                    Text(ShellStrings.text("On a controller"))
                }

                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        hint(Image(systemName: "plusminus"),
                             ShellStrings.text("Hold - and + (View + Menu) together for 2 seconds to quit to the launcher"))
                        hint(Image(systemName: "house"),
                             ShellStrings.text("Hold Home for 2 seconds to quit (requires Home button override)"))
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    if canOpenHomeButtonSettings {
                        Button(action: onOpenHomeButtonSettings) {
                            actionLabel(ShellStrings.text("Open Game Controller Settings"),
                                        note: ShellStrings.text("Add NX2Apple Online under Home Button Override."),
                                        symbol: "gearshape")
                        }
                        .accessibilityIdentifier("controllers.homeSettings")
                        .shellTarget("ctl.homeSettings", action: onOpenHomeButtonSettings)
                    }
                } header: {
                    Text(ShellStrings.text("In a game"))
                } footer: {
                    Text(ShellStrings.text("By default on iOS, holding the controller Home button opens the Apple Games app. To let NX2Apple Online use it, go to Settings > General > Game Controller > Home Button Override, then add NX2Apple Online."))
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(ShellPalette.background)
            .onChange(of: focus.id) { _, id in
                guard focus.visible, let id, id.hasPrefix("ctl.") else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(id == "ctl.close" ? "ctl.top" : id,
                                   anchor: id == "ctl.close" ? .top : .center)
                }
            }
        }
        .tint(ShellPalette.cream)
        .foregroundStyle(.primary).preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in revision += 1 }
    }

    private func deadzoneLabel(_ option: String) -> String {
        option == "default" ? ShellStrings.text("Default") : "\(option)%"
    }

    private func rumbleLabel(_ gain: Double) -> String {
        if gain < 0.05 { return ShellStrings.text("Off") }
        return String(format: "%.1fx", gain)
    }

    private func actionLabel(_ title: String, note: String, symbol: String, value: String = "") -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).lineLimit(nil).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(note).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(nil).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: symbol)
            }
            .labelStyle(SettingsRowLabelStyle())
            Spacer(minLength: 8)
            if !value.isEmpty { Text(value).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }

    private func hint(_ icon: some View, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            icon.frame(width: 22).foregroundStyle(.white.opacity(0.75))
            Text(label).shellText(14.5).foregroundStyle(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

private struct ControllerRow: View {
    let controller: ControllerInfo
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 16) {
                        icon
                        name
                    }
                    BatteryChip(controller: controller)
                }
            } else {
                HStack(spacing: 16) {
                    icon.fixedSize()
                    name.frame(maxWidth: .infinity, alignment: .leading)
                    BatteryChip(controller: controller)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("controller.\(controller.id)")
    }
    private var icon: some View {
        Image(systemName: "gamecontroller.fill").font(.system(size: 20))
            .frame(width: 48, height: 48)
            .background(.white.opacity(0.07), in: Circle())
            .foregroundStyle(.white.opacity(0.9))
            .accessibilityHidden(true)
    }
    private var name: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(controller.player).textCase(.uppercase).shellText(10.5, .bold, relativeTo: .caption2).tracking(1.4)
                .foregroundStyle(ShellPalette.cream.opacity(0.8))
            Text(controller.name).shellText(16, .semibold)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The Mac console's battery chip: an outline battery with its fill, and the percentage. Low is amber.
struct BatteryChip: View {
    let controller: ControllerInfo
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let low = (controller.batteryPercent ?? 100) < 20 && !controller.charging
        let tint: Color = low ? ShellPalette.attention : controller.charging ? ShellPalette.ready : .white.opacity(0.75)
        HStack(spacing: 7) {
            if let percent = controller.batteryPercent {
                BatteryShape(fraction: Double(percent) / 100, charging: controller.charging).foregroundStyle(tint)
                Text("\(percent)%").monospacedDigit()
            } else {
                Text(ShellStrings.text("No battery level"))
            }
        }
        .lineLimit(typeSize.isAccessibilitySize && controller.batteryPercent == nil ? nil : 1)
        .fixedSize(horizontal: !typeSize.isAccessibilitySize || controller.batteryPercent != nil, vertical: true)
        .shellText(12.5, .semibold, relativeTo: .footnote)
        .foregroundStyle(controller.batteryPercent == nil ? .white.opacity(0.62) : tint)
        .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: 28)
        .background(.white.opacity(0.06), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let level = controller.batteryPercent.map { "\($0)%" } ?? ShellStrings.text("No battery level")
        return controller.charging ? level + ", " + ShellStrings.text("Charging") : level
    }
}

private struct BatteryShape: View {
    let fraction: Double
    let charging: Bool
    var body: some View {
        HStack(spacing: 1) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).strokeBorder(lineWidth: 1.2).opacity(0.7)
                RoundedRectangle(cornerRadius: 1.5).padding(2.5)
                    .frame(width: max(7, 22 * min(1, max(0, fraction))))
            }.frame(width: 22, height: 11)
                .overlay {
                    if charging {
                        Image(systemName: "bolt.fill").font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 1)
                            .background(ShellPalette.surface, in: Capsule())
                    }
                }
            RoundedRectangle(cornerRadius: 1).frame(width: 1.5, height: 4).opacity(0.7)
        }.accessibilityHidden(true)
    }
}
