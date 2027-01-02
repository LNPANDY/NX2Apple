import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// A game's launch options: the settings its Mac app was packed with (dm/launcher.json), drawn as the
/// iPhone launcher draws them, grouped by section. The basic settings come first, then the game's mods, and the rest
/// under Advanced settings. A row of the list is a saved choice in the app's own preferences domain (SavedChoices.swift), which the
/// app reads at every start; Play passes only the launch overrides (what the list has no row for, the mods) as its environment.
struct LaunchOptionsView: View {
    @ObservedObject var m: BuildStore
    @EnvironmentObject var loc: Localizer
    @ObservedObject var library: GameLibrary
    let gameID: UUID
    var globalControls: ControlLayout? = nil
    @State private var showControllerMapping = false
    var controllerMappingPresentation: Binding<Bool>? = nil
    private var mappingPresentation: Binding<Bool> { controllerMappingPresentation ?? $showControllerMapping }
    @Environment(\.dismiss) private var dismiss
    @State private var advancedOpen = false
    @State private var category: LaunchCategory = .game
    @State private var defaultsSaved = false   // Use for new games ran: the note says so until the sheet closes
    @State private var askingTested = false   // Use tested values asks first (#453)
    /// Build this game…: the launcher closes the sheet and opens the Builds page with this game's form (nil in a test).
    var onBuild: (LibraryGame) -> Void = { _ in }
    /// The cheats have a sheet of their own: the launcher closes this one and opens them (nil: the row does nothing).
    var openCheats: ((UUID) -> Void)? = nil
    var openAmiibo: ((UUID) -> Void)? = nil
    var initialCategory: LaunchCategory = .game
    var initialAdvancedOpen = false
    var savesDevicectl: DeviceControl? = nil
    var savesListDevices: (() -> [AppleDevice])? = nil
    @State private var initializedSelection = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var choicesRevision = 0   // bumped by a change: the values are read from the store again
    @StateObject private var recipes = ModBuildStore()
    @State private var modsRevision = 0   // bumped by Refresh: the folder is read again
    @State private var frameTimesRevision = 0   // bumped by the switch and Refresh: the recordings are read again
    @EnvironmentObject private var focus: PadFocus
    @EnvironmentObject private var saveSettings: SaveSettingsStore   // the global setup and this game's own choices (SaveLocation.swift)
    @EnvironmentObject private var players: PlayerProfileStore
    @Environment(\.dsSheetMaxHeight) private var maxHeight

    private var game: LibraryGame? { library.games.first { $0.id == gameID } }
    private var settings: [LaunchSetting]? {
        game.flatMap { $0.desktopSettings(repo: m.repo.path, labels: loc.t) }
    }
    private var store: SavedChoices? { game.map { SavedChoices(app: $0.appPath, titleID: $0.titleID) } }
    /// A saved choice for a row of the list, else the tested default; what only this launcher has comes from the library.
    private func value(_ s: LaunchSetting, _ game: LibraryGame) -> String {
        _ = choicesRevision
        return s.storeBacked ? (store?.current(s) ?? s.def) : game.launchValue(s)
    }
    private var modsFolder: URL? { game.map { GameMod.folder(for: $0, library: library.folder) } }
    private var mods: [GameMod] {
        _ = modsRevision
        guard let game, let modsFolder else { return [] }
        return GameMod.list(in: modsFolder, titleID: game.titleID)
    }

    var body: some View {
        let _ = choicesRevision
        let destination = game.map(LaunchDestination.init) ?? .none
        let shown = destination.categories.contains(category) ? category : (destination.categories.first ?? .game)
        // Always as high as a sheet may be, the height a game with many options has: the sheet keeps its size when a part or a game has less
        DSSheetStackLayout(width: LauncherSheet.width, maxHeight: maxHeight, fill: true) {
            VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom) {
                DSSheetHeader(title: loc.t("launch.title"), message: game?.displayName(loc.lang) ?? "")
                Spacer()
                // One action at the top while a setting differs from its tested value: it asks first and names how many change (#453)
                if destination == .mac, let game, let settings, !Self.changed(settings, value: { value($0, game) }).isEmpty {
                    Button(loc.t("launch.useTested")) { askingTested = true }
                        .buttonStyle(DSSecondaryButtonStyle())
                        .padTarget("opt.useTested", scope: "launch") { askingTested = true }
                }
            }
            .padding(.horizontal, DSSheetInsets.horizontal).padding(.top, DSSheetInsets.vertical).padding(.bottom, DSSheetInsets.gap)
            // The selector stays where it is while the content below it scrolls
            if !destination.categories.isEmpty {
                LauncherSegmented(options: destination.categories.map { ($0.rawValue, loc.t($0.labelKey)) }, selection: shown.rawValue, size: 13, semibold: true) {
                    category = LaunchCategory(rawValue: $0) ?? .game
                }
                .accessibilityElement(children: .contain).accessibilityLabel(loc.t("launch.title"))
                .padTarget("opt.category", scope: "launch", activate: { moveCategory(1, in: destination) }, adjust: { moveCategory($0, in: destination) })
                .padding(.horizontal, DSSheetInsets.horizontal).padding(.bottom, DSSheetInsets.gap)
            }
            }
            VStack(alignment: .leading, spacing: 0) {
                if let game {
                    if destination == .none { noBuild(game) } else { content(game, destination: destination, category: shown) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer(game, destination: destination, category: shown)
        }
        .padScope("launch", focus)
        .onAppear {
            if !initializedSelection {
                initializedSelection = true
                category = initialCategory
                advancedOpen = initialAdvancedOpen
            }
            library.migrateLaunchOptions()
        }
        .onChange(of: mappingPresentation.wrappedValue) { open in
            // The launcher owns routing when embedded, while standalone sheets keep the same scope behavior.
            if controllerMappingPresentation == nil { focus.scope = open ? "controls" : "launch" }
        }
        .sheet(item: Binding(get: { recipes.request }, set: { if $0 == nil, recipes.request != nil { recipes.cancel() } })) { request in
            ModBuildPrompt(recipe: request.recipe, cancel: recipes.cancel) {
                recipes.confirm(request.id, builder: ModBuilder(runner: m.runner),
                                python: BundledTools.python() ?? m.deps.pythonPath, log: m.log, loc: loc)
            }
            .environmentObject(focus).environmentObject(loc)
        }
        .onChange(of: recipes.request?.id) { id in focus.scope = id == nil ? "launch" : "modBuild" }
        .onDisappear { recipes.cancel() }
        .sheet(isPresented: $askingTested) {
            if let game, let settings {
                let count = Self.changed(settings, value: { value($0, game) }).count
                LauncherConfirmSheet(title: loc.t("launch.useTested"), subtitle: game.displayName(loc.lang),
                                     note: count == 1 ? loc.t("launch.useTestedOne") : String(format: loc.t("launch.useTestedMany"), count),
                                     cancelTitle: loc.t("saves.cancel"), confirmTitle: loc.t("launch.useTested"), scope: "tested",
                                     cancel: { askingTested = false }, confirm: { askingTested = false; reset(settings) })
                    .environmentObject(focus).environmentObject(loc)
            }
        }
        .onChange(of: askingTested) { open in focus.scope = open ? "tested" : "launch" }
        .sheet(isPresented: mappingPresentation) {
            if let game {
                GameControllerMappingView(game: game, globalControls: globalControls)
                    .environmentObject(focus).environmentObject(loc).launcherDropdownHost()
            }
        }
        .frame(width: LauncherSheet.width)
        .background(LauncherPalette.background)
        .font(DS.Font.body)
        .launcherAppearance()
        .tint(LauncherPalette.accent)
    }

    private func moveCategory(_ by: Int, in destination: LaunchDestination) {
        let all = destination.categories
        guard !all.isEmpty else { return }
        let at = all.firstIndex(of: category) ?? 0
        category = all[(at + by + all.count) % all.count]
    }

    /// A game with no build for any destination: one explanation, and Build this game… with the game's form filled in.
    private func noBuild(_ game: LibraryGame) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(loc.t("launch.noBuild")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button(loc.t("library.setUpBuild")) { dismiss(); onBuild(game) }
                .buttonStyle(LauncherSecondaryButtonStyle()).launcherRowControls()
                .disabled(m.running || game.inputs["base", default: []].isEmpty)
                .padTarget("opt.build", scope: "launch", enabled: !m.running && !game.inputs["base", default: []].isEmpty) { if !m.running { dismiss(); onBuild(game) } }
        }
        .padding(30).frame(maxWidth: .infinity, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func content(_ game: LibraryGame, destination: LaunchDestination, category: LaunchCategory) -> some View {
        let stack = VStack(alignment: .leading, spacing: 24) {
            switch category {
            case .game, .performance: settingsCategory(game, category)
            case .mods: modsAndCheats(game, destination: destination)
            case .saves: saves(game, destination: destination)
            }
            // one footnote under the last group: where the choices are kept
            Text(loc.t("launch.applied")).font(DS.Font.footnote).foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true).padding(.top, -DS.Space.m)
        }
        .padding(.horizontal, DSSheetInsets.horizontal).padding(.bottom, DSSheetInsets.gap)
        ViewThatFits(in: .vertical) {
            stack.fixedSize(horizontal: false, vertical: true)
            ScrollViewReader { proxy in
                ScrollView(.vertical) { stack }
                    .onChange(of: focus.focused) { id in if let id { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } } }
            }
        }
        .id(category)   // each part opens at its top
    }

    /// Game and Performance: the rows of the game's list that belong to the part, basic first, the rest under Advanced settings.
    @ViewBuilder private func settingsCategory(_ game: LibraryGame, _ category: LaunchCategory) -> some View {
        if category == .game, SavedChoices.appReadsControllerMappings(app: game.appPath) {
            Button(loc.t("controls.mapping")) { mappingPresentation.wrappedValue = true }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .padTarget("opt.controllerMapping", scope: "launch") { mappingPresentation.wrappedValue = true }
        }
        if let settings, !settings.isEmpty {
            let visible = settings.filter { LaunchCategory.of($0) == category && $0.isShown(in: settings) { value($0, game) } }
            if category == .performance, let note = ResolutionNote.text(settings, shown: { $0.isShown(in: settings) { value($0, game) } }, t: loc.t) { resolutionNote(note) }
            groups(visible.filter(\.isBasic), game, all: settings)
            if category == .performance { frameTimesSection(game) }
            let advanced = visible.filter { !$0.isBasic }
            if !advanced.isEmpty {
                card {
                    Button { withAnimation(LauncherMotion.animation(.easeInOut(duration: 0.18), reduceMotion: reduceMotion)) { advancedOpen.toggle() } } label: {
                        HStack(spacing: 8) {
                            Text(loc.t("launch.advanced")).font(DS.Font.body)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(LauncherPalette.secondaryText)
                                .rotationEffect(.degrees(advancedOpen ? 90 : 0))
                            Spacer()
                            Text(String(format: loc.t("launch.advancedCount"), advanced.count)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                        }
                        .padding(.horizontal, 18).frame(minHeight: 52).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padTarget("opt.advanced", scope: "launch", radius: 14) { withAnimation(LauncherMotion.animation(.easeInOut(duration: 0.18), reduceMotion: reduceMotion)) { advancedOpen.toggle() } }
                }
                if advancedOpen { groups(advanced, game, all: settings) }
            }
        } else if category == .game {
            Text(loc.t("launch.none")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        if category == .performance, settings?.contains(where: { LaunchCategory.of($0) == .performance && $0.isShown(in: settings ?? []) { value($0, game) } }) != true {
            Text(loc.t("launch.noPerformance")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Mods (Mac only: they replace files of the Mac app) and the cheats, which have their own sheet.
    @ViewBuilder private func modsAndCheats(_ game: LibraryGame, destination: LaunchDestination) -> some View {
        if destination == .mac { modsSection(game) }
        VStack(alignment: .leading, spacing: 10) {
            heading(loc.t("cheats.menu"))
            card {
                actionRow(title: loc.t("cheats.menu"), detail: loc.t(game.cheatsNeedIOSNote ? "launch.cheatsIOSNote" : "launch.cheatsNote"),
                          button: loc.t("launch.open"), id: "opt.cheats") { openCheats?(game.id) }
            }
        }
        VStack(alignment: .leading, spacing: 10) {
            heading(loc.t("amiibo.title"))
            card {
                actionRow(title: loc.t("amiibo.menuButton"), detail: loc.t("amiibo.subtitle"),
                          button: loc.t("launch.open"), id: "opt.amiibo") { openAmiibo?(game.id) }
            }
        }
    }

    /// Saves: unified Mac save location/import/export, cloud saves, and Mac <-> iPhone/iPad transfer.
    @ViewBuilder private func saves(_ game: LibraryGame, destination: LaunchDestination) -> some View {
        GameSavesSection(game: game, settings: saveSettings, players: players, padScope: "launch")
        if destination == .mac { CloudSavesCard(game: game, overrides: saveSettings, players: players, padScope: "launch") }
        if SaveEngines.forApp(game.appPath, titleID: game.titleID).managesSavesInLauncher {
            LaunchOptionsDeviceSavesCard(m: m, game: game, saveSettings: saveSettings, devicectl: savesDevicectl, listDevices: savesListDevices)
        }
    }

    private func actionRow(title: String, detail: String, button: String, id: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(DS.Font.body)
                Text(detail).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(button, action: action).buttonStyle(LauncherSecondaryButtonStyle()).launcherRowControls()
                .accessibilityLabel(title)
                .padTarget(id, scope: "launch", activate: action)
        }
        .padding(.horizontal, 18).padding(.vertical, 13).frame(minHeight: 52)
    }

    /// The button row: Use for new games (its scope in the tooltip) and Done. Use tested values is at the top of the sheet. Use for
    /// new games copies this game's language, display and rumble into the defaults other games start from, and says so once done.
    private func footer(_ game: LibraryGame?, destination: LaunchDestination, category: LaunchCategory) -> some View {
        DSSheetButtonRow(leading: {
            if defaultsSaved, destination == .mac, category == .game {
                Text(loc.t("launch.useForNewDone")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).lineLimit(2)
            }
        }, buttons: {
            if destination == .mac, let game, let settings, category == .game {
                Button(loc.t("launch.useForNew")) { useForNewGames(game, settings) }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .help(loc.t("launch.useForNewHelp"))
                    .accessibilityLabel(loc.t("launch.useForNewLabel"))
                    .padTarget("opt.useForNew", scope: "launch") { useForNewGames(game, settings) }
            }
            DSSheetPrimaryButton(loc.t("launch.done")) { dismiss() }
                .padTarget("opt.done", scope: "launch", focusColor: DS.Color.accentOn) { dismiss() }
        })
        .padding(.horizontal, DSSheetInsets.horizontal).padding(.top, DSSheetInsets.buttons).padding(.bottom, DSSheetInsets.vertical)
    }

    /// This game's language, display and rumble become what a game added from now on starts with (PersonalDefaults). Nothing changes in
    /// the games already in the library, this one included.
    private func useForNewGames(_ game: LibraryGame, _ settings: [LaunchSetting]) {
        var personal = PersonalDefaults.load()
        for s in settings where PersonalDefaults.envs.contains(s.env) {
            let current = value(s, game)
            switch s.env {
            case "DM_LANG": personal.set(current, for: "DM_LANG")
            case "DM_FULLSCREEN": personal.set(current == "1" ? "1" : "", for: "DM_FULLSCREEN")
            case "DM_RUMBLE": personal.set(current == s.offValue ? "0" : "", for: "DM_RUMBLE")
            default: break
            }
        }
        personal.save()
        defaultsSaved = true
    }

    // ---- groups of settings ----

    @ViewBuilder private func groups(_ rows: [LaunchSetting], _ game: LibraryGame, all: [LaunchSetting]) -> some View {
        // A sub-setting (needs) is drawn only while its parent has the value; a section left empty is not drawn
        let shown = rows.filter { $0.isShown(in: all) { value($0, game) } }
        ForEach(LaunchSetting.orderedSections(shown), id: \.self) { section in
            let inSection = shown.filter { $0.sectionTitle == section }
            VStack(alignment: .leading, spacing: 10) {
                heading(sectionName(section))
                card {
                    if inSection.contains(where: { $0.env == "DM_MOTION" }) {
                        MotionSourceRow(preview: .init(motionValues(game, all)))
                        divider
                    }
                    ForEach(inSection) { s in
                        row(s, game, all: all)
                        if s.id != inSection.last?.id { divider }
                    }
                }
            }
        }
    }

    private func motionValues(_ game: LibraryGame, _ settings: [LaunchSetting]) -> [String: String] {
        var values = game.motionDefaults()
        if globalControls?.padMerge == true { values["DM_PAD_MERGE"] = "1" }
        for row in settings where ["DM_MOTION", "DM_MOTION_HID", "DM_PAD_PRESS_TO_JOIN", "DM_PAD_MERGE", "DM_KBD_PLAYER"].contains(row.env) {
            if !row.storeBacked || values[row.env] == nil { values[row.env] = value(row, game) }
        }
        return values.merging(game.controllerLaunchOverrides) { _, explicit in explicit }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(DS.Font.headline).foregroundStyle(DS.Color.textSecondary).padding(.leading, 2)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .background(LauncherPalette.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(LauncherPalette.cardBorder))
    }

    private var divider: some View { Divider().opacity(0.25).padding(.leading, 18) }

    /// Why there is no resolution row (#574), above the settings, where the player looks for one.
    private func resolutionNote(_ note: ResolutionNote.Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "info.circle").font(.system(size: 13)).foregroundStyle(LauncherPalette.secondaryText)
            VStack(alignment: .leading, spacing: 3) {
                Text(note.title).font(DS.Font.body)
                if let detail = note.detail {
                    Text(detail).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LauncherPalette.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(LauncherPalette.cardBorder))
        .accessibilityElement(children: .combine)
    }

    /// The translated heading of a section this launcher knows; a section it does not know is drawn under its own name.
    private func sectionName(_ section: String) -> String {
        let key = "launch.section." + section
        let name = loc.t(key)
        return name == key ? section : name
    }

    /// A setting's text in the launcher's language when this launcher has it (a game's launcher.json is in English), else the list's own.
    private func text(_ key: String, _ fallback: String) -> String {
        guard loc.lang != .en else { return fallback }
        let translated = loc.t(key)
        return translated == key ? fallback : translated
    }
    private func label(_ s: LaunchSetting) -> String { text("launch.set." + s.env, s.label) }
    private func note(_ s: LaunchSetting) -> String { s.note.isEmpty ? "" : text("launch.set." + s.env + ".note", s.note) }
    /// The note under a row: the chosen value's own note when the table has one (launch.opt.<VAR>.<value>.note), else the setting's.
    private func note(_ s: LaunchSetting, _ value: String) -> String { s.optionNotes[value] ?? note(s) }

    private func set(_ s: LaunchSetting, _ value: String) {
        if s.storeBacked { store?.set(s, value) } else { library.setLaunchOption(s, value, for: gameID) }
        choicesRevision += 1
    }

    /// The settings whose value differs from the game profile's tested default, hidden sub-settings included: what Use tested values
    /// changes (#453). The same test as each row's dot.
    static func changed(_ settings: [LaunchSetting], value: (LaunchSetting) -> String) -> [LaunchSetting] {
        settings.filter { !$0.isDefault(value($0)) }
    }

    /// Use tested values: the per-setting reset of every choice, so each setting takes its tested default again.
    private func reset(_ settings: [LaunchSetting]) {
        store?.reset(settings)
        library.resetLaunchOptions(for: gameID)
        choicesRevision += 1
    }

    /// Docked unless the console mode chosen is handheld (DM_OPMODE 0), for the render scale's pixels.
    private func docked(_ game: LibraryGame, _ all: [LaunchSetting]) -> Bool {
        all.first { $0.env == "DM_OPMODE" }.map { value($0, game) != "0" } ?? true
    }

    @ViewBuilder private func row(_ s: LaunchSetting, _ game: LibraryGame, all: [LaunchSetting]) -> some View {
        let value = self.value(s, game)
        let isDocked = docked(game, all)
        let pixels = s.kind == "range" ? s.pixels(scale: Double(value) ?? 1, docked: isDocked) : nil
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                ChangedLabel(text: label(s), changed: !s.isDefault(value), hint: loc.t("launch.changedDot"))
                if let full = s.kind == "range" ? s.pixels(scale: 1, docked: isDocked) : nil {
                    // The render scale in pixels: the share of the game's own size in the console mode chosen
                    Text(String(format: loc.t(isDocked ? "launch.scaleOfDocked" : "launch.scaleOfHandheld"), Int(((Double(value) ?? 1) * 100).rounded()), full))
                        .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                } else if !note(s, value).isEmpty {
                    Text(note(s, value)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control(s, value, pixels: pixels).launcherRowControls().frame(width: LaunchControl.width, alignment: .trailing)
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
        .frame(minHeight: 52)
        .padTarget("opt." + s.env, scope: "launch", radius: 10, activate: { step(s, value, 1) }, adjust: { step(s, value, $0) })
    }

    /// A controller's step through a setting: the next or previous choice (wrapping), the slider by its step, the switch flipped.
    private func step(_ s: LaunchSetting, _ value: String, _ by: Int) {
        switch s.kind {
        case "choice":
            let values = (s.options ?? []).map { $0[0] }
            guard !values.isEmpty else { return }
            let at = values.firstIndex(of: value) ?? 0
            set(s, values[(at + by + values.count) % values.count])
        case "range":
            let lo = s.min ?? 0, hi = s.max ?? 1, st = s.step ?? 0.05
            let next = min(max(((Double(value) ?? lo) / st).rounded() * st + Double(by) * st, lo), hi)
            set(s, String(format: "%.2f", next))
        default:
            set(s, value == s.onValue ? s.offValue : s.onValue)
        }
    }

    /// The setting's control in the column every row shares: a segmented choice or a slider fills it, a dropdown is LauncherControl.width wide
    /// at its right edge, and a toggle keeps its size there. A slider ends in a reset arrow while its value differs from the
    /// tested default: a slider is hard to put back on the exact default by hand. Its slot is always there, so the slider keeps its length.
    @ViewBuilder private func control(_ s: LaunchSetting, _ value: String, pixels: String?) -> some View {
        HStack(spacing: 10) {
            switch s.kind {
            case "choice":
                let options = (s.options ?? []).map { (value: $0[0], label: text("launch.opt.\(s.env).\($0[0])", $0.count > 1 ? $0[1] : $0[0])) }
                if LaunchControl.isSegmented(env: s.env, labels: options.map(\.label)) {
                    LauncherSegmented(options: options, selection: value) { set(s, $0) }
                } else {
                    LauncherDropdown(options: options, selection: value, label: label(s), fill: true) { set(s, $0) }
                }
            case "range":
                let lo = s.min ?? 0, hi = s.max ?? 1
                let readout = pixels ?? (s.env == "DM_MOTION_GAIN" ? (Double(value) ?? lo).formatted(.number.precision(.fractionLength(2))) : "\(Int(((Double(value) ?? 0) * 100).rounded()))%")
                LauncherSlider(value: Double(value) ?? Double(s.def) ?? lo, range: lo...hi, step: s.step ?? 0.05) {
                    set(s, String(format: "%.2f", $0))
                }
                .accessibilityLabel(label(s))
                .accessibilityValue(readout)
                Text(readout)
                    .font(DS.Font.bodyStrong).monospacedDigit().foregroundStyle(LauncherPalette.secondaryText)
                    .frame(width: LaunchControl.valueWidth, alignment: .trailing)
                ZStack {
                    if Double(value) != Double(s.def) {
                        Button { set(s, s.def) } label: {
                            Image(systemName: "arrow.uturn.backward.circle").font(.system(size: 15))
                                .foregroundStyle(LauncherPalette.secondaryText).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(loc.t("launch.rowReset"))
                        .accessibilityLabel(Self.resetLabel(loc, label(s)))
                    }
                }
                .frame(width: 16)
            default:
                if let names = Self.segmentedSwitch[s.env] {
                    // A switch whose two states are names, not on and off: Window or Fullscreen, as Settings > General (#1458)
                    LauncherSegmented(options: [(s.offValue, loc.t(names.off)), (s.onValue, loc.t(names.on))],
                                      selection: value == s.onValue ? s.onValue : s.offValue) { set(s, $0) }
                } else {
                    Spacer(minLength: 0)
                    Toggle(label(s), isOn: Binding(get: { value == s.onValue }, set: { set(s, $0 ? s.onValue : s.offValue) }))
                        .labelsHidden().toggleStyle(LauncherSwitchStyle())
                }
            }
        }
    }

    /// The switches drawn as two named segments, by env: the keys of the off and the on segment.
    static let segmentedSwitch: [String: (off: String, on: String)] = ["DM_FULLSCREEN": ("launch.display.window", "launch.display.fullscreen")]

    /// What VoiceOver says for a row's reset button: the action and the setting it resets.
    @MainActor static func resetLabel(_ loc: Localizer, _ setting: String) -> String {
        loc.t("launch.rowReset") + ": " + setting
    }

    // ---- mods ----

    @ViewBuilder private func modsSection(_ game: LibraryGame) -> some View {
        if game.isMacNativeGamesBuild {
            LauncherNotice(LauncherNoticeItem(id: "launch.modsMNG", tone: .info, title: loc.t("launch.mods"),
                                              detail: loc.t("launch.modsMNG")), scope: "launch")
        } else {
            overlayModsSection(game)
        }
    }

    /// The game's mods folder as switches. A mod changes the files the game reads, saves included: the note says so, and
    /// Show saves opens the folder to back them up before switching one.
    @ViewBuilder private func overlayModsSection(_ game: LibraryGame) -> some View {
        let list = mods
        VStack(alignment: .leading, spacing: 10) {
            heading(loc.t("launch.mods"))
            card {
                if list.isEmpty {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(loc.t("launch.modsNone")).font(DS.Font.body)
                            Text(loc.t("launch.modsHow")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 18).padding(.vertical, 13)
                } else {
                    ForEach(list) { mod in
                        if let folder = mod.recipeFolder {
                            recipeRow(folder, game: game)
                        } else {
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(mod.name).font(DS.Font.body).lineLimit(1)
                                    if !mod.usable {
                                        Text(loc.t("launch.modCode")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                                    }
                                }
                                Spacer(minLength: 12)
                                Toggle(mod.name, isOn: Binding(get: { mod.usable && game.mods.contains(mod.name) },
                                                         set: { library.setMod(mod.name, on: $0, for: gameID) }))
                                    .labelsHidden().toggleStyle(LauncherSwitchStyle()).disabled(!mod.usable)
                            }
                            .padding(.horizontal, 18).padding(.vertical, 13).frame(minHeight: 52)
                            .padTarget("mod." + mod.name, scope: "launch", radius: 10, enabled: mod.usable,
                                       activate: { if mod.usable { library.setMod(mod.name, on: !game.mods.contains(mod.name), for: gameID) } },
                                       adjust: { _ in if mod.usable { library.setMod(mod.name, on: !game.mods.contains(mod.name), for: gameID) } })
                        }
                        divider
                    }
                }
                if list.isEmpty { divider }
                HStack(spacing: 10) {
                    Spacer()
                    Button(loc.t("launch.modsRefresh")) { modsRevision += 1 }
                        .padTarget("mods.refresh", scope: "launch") { modsRevision += 1 }
                    Button(loc.t("launch.modsOpen")) { openModsFolder() }
                        .padTarget("mods.open", scope: "launch") { openModsFolder() }
                    Button(loc.t("launch.savesShow")) { showSaves(game) }
                        .padTarget("mods.saves", scope: "launch") { showSaves(game) }
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            Text(loc.t(list.count > 1 ? "launch.modsNoteOrder" : "launch.modsNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .padding(.leading, 2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func recipeRow(_ folder: URL, game: LibraryGame) -> some View {
        let name = folder.lastPathComponent
        let busy = recipes.active == name
        let enabled = busy || (recipes.active == nil && !m.running)
        let error = recipes.failure.flatMap { $0.name == name ? $0.message : nil }
        let action: () -> Void = {
            if busy { recipes.cancel(); return }
            guard !m.running else { return }
            let source = ModGame(app: game.appPath, output: game.outputDirectory, titleID: game.titleID)
            recipes.prepare(folder, game: source, log: m.log, loc: loc)
        }
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(DS.Font.body).lineLimit(1)
                Text(error ?? loc.t(busy ? "launch.modBuilding" : "launch.modNeedsBuild"))
                    .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button(loc.t(busy ? "build.cancel" : "launch.modBuild"), action: action)
                .buttonStyle(LauncherSecondaryButtonStyle()).disabled(!enabled).fixedSize()
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
        .padTarget("mod." + name, scope: "launch", radius: 10, enabled: enabled, activate: action)
    }

    // ---- frame times ----

    /// Recording frame times (FrameTimes.swift): the switch for the next Play, and the last recordings with their numbers.
    @ViewBuilder private func frameTimesSection(_ game: LibraryGame) -> some View {
        let _ = frameTimesRevision
        let folder = FrameTimes.folder(titleID: game.titleID, library: library.folder)
        let recent = Array(FrameTimes.recordings(in: folder).prefix(3))
        let on = Binding(get: { _ = frameTimesRevision; return FrameTimes.enabled(titleID: game.titleID) },
                         set: { FrameTimes.setEnabled($0, titleID: game.titleID); frameTimesRevision += 1 })
        VStack(alignment: .leading, spacing: 10) {
            heading(loc.t("launch.frameTimes"))
            card {
                HStack(spacing: 16) {
                    Text(loc.t("launch.frameTimesRecord")).font(DS.Font.body)
                    Spacer(minLength: 12)
                    Toggle(loc.t("launch.frameTimesRecord"), isOn: on).labelsHidden().toggleStyle(LauncherSwitchStyle())
                }
                .padding(.horizontal, 18).padding(.vertical, 13).frame(minHeight: 52)
                .padTarget("frameTimes.record", scope: "launch", radius: 10,
                           activate: { on.wrappedValue.toggle() }, adjust: { _ in on.wrappedValue.toggle() })
                divider
                if recent.isEmpty {
                    Text(loc.t("launch.frameTimesNone")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                    divider
                }
                ForEach(recent, id: \.self) { file in
                    FrameTimesRecordingView(file: file, t: loc.t)
                    divider
                }
                HStack(spacing: 10) {
                    Spacer()
                    Button(loc.t("launch.modsRefresh")) { frameTimesRevision += 1 }
                        .padTarget("frameTimes.refresh", scope: "launch") { frameTimesRevision += 1 }
                    Button(loc.t("launch.frameTimesOpen")) { openFolder(folder) }
                        .padTarget("frameTimes.open", scope: "launch") { openFolder(folder) }
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            Text(loc.t("launch.frameTimesNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .padding(.leading, 2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func openFolder(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    private func openModsFolder() {
        guard let folder = modsFolder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
        modsRevision += 1
    }

    /// The app's saves (dm/mac/launcher.c: ~/Library/Application Support/nxnative/<title ID>/), to back them up.
    private func showSaves(_ game: LibraryGame) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nxnative").appendingPathComponent(game.titleID)
        let save = support.appendingPathComponent("save")
        let target = FileManager.default.fileExists(atPath: save.path) ? save : support
        if FileManager.default.fileExists(atPath: target.path) { NSWorkspace.shared.activateFileViewerSelecting([target]) }
        else { NSWorkspace.shared.open(support.deletingLastPathComponent()) }
    }
}

/// The note of a game whose build has no render scale row (#574). The row comes only with a render scale hook in the engine
/// for that game (today Breath of the Wild and Tears of the Kingdom, #534), so a player of another game looks for a resolution
/// setting and finds none. The note says so and names the rows of the sheet that come closest, Console mode and Upscaling,
/// with their labels as the sheet shows them and where they are when they sit under Advanced settings.
enum ResolutionNote {
    struct Text: Equatable {
        let title: String
        let detail: String?
    }

    /// The rows that come closest to a resolution setting, in the order the note names them.
    static let closest = ["DM_OPMODE", "DM_PRESENT_UPSCALE"]

    /// nil when the list has a render scale row (shown or not: the build has one), or no row at all. `shown` is the sheet's own test
    /// for a sub-setting (needs), so the note names only rows the player can find.
    static func text(_ settings: [LaunchSetting], shown: (LaunchSetting) -> Bool = { _ in true }, t: (String) -> String) -> Text? {
        guard !settings.isEmpty, !settings.contains(where: { $0.env == "DM_RENDER_SCALE" }) else { return nil }
        let names = closest.compactMap { env in settings.first { $0.env == env && shown($0) } }
            .map { $0.isBasic ? $0.label : String(format: t("launch.noResolution.advanced"), $0.label) }
        let detail: String?
        switch names.count {
        case 0: detail = nil
        case 1: detail = String(format: t("launch.noResolution.one"), names[0])
        default: detail = String(format: t("launch.noResolution.two"), names[0], names[1])
        }
        return Text(title: t("launch.noResolution"), detail: detail)
    }
}

/// A setting's label, with a small amber dot before it while its value differs from the game profile's tested default (#453). VoiceOver
/// reads the dot as "Changed from the tested value" after the label.
struct ChangedLabel: View {
    let text: String
    let changed: Bool
    let hint: String
    var body: some View {
        HStack(spacing: 7) {
            if changed {
                Circle().fill(LauncherPalette.building).frame(width: 6, height: 6)
                    .help(hint)
                    .accessibilityLabel(hint)
            }
            Text(text).font(DS.Font.body)
        }
        .accessibilityElement(children: .combine)
    }
}
