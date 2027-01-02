import SwiftUI
import NXCore
import NXLauncher
import NXModel

// The Settings page: a selector for General, Library, Controls and Tools, then the cards of the one chosen. The page owns what only the app can give the cards: the switches kept in the app's
// defaults (the console prompt, build notifications, return after play, the check of a new app's first start), the library and the Copy diagnostics report.

struct SettingsPage: View {
    let build: BuildStore   // whether a build runs turns off the update and pull buttons
    let updates: AppUpdateStore
    let repo: RepoStore
    let engine: EngineSyncStore
    let dependencies: DependencyStore
    @ObservedObject var library: GameLibrary
    var players: PlayerProfileStore? = nil
    var sticks: StickDeadzoneStore? = nil   // Controls: StickDeadzoneCard
    var saveSettings: SaveSettingsStore? = nil   // the cloud saves and save folder for every game (GlobalSavesCard)
    var diagnostics: (LibraryGame?, @escaping (String) -> Void) -> Void = { _, _ in }   // the report of Copy diagnostics (LauncherStores)
    var onChooseLibraryFolder: () -> Void = {}
    var onOpenControls: () -> Void = {}
    var onOpenControllers: () -> Void = {}   // the Controllers sheet (the console mode's list, with the player-mode setting)
    var onRunSetup: (() -> Void)?   // the guided first-run setup, again (nil where there is none)
    var controlChanges = 0
    var padMerge: Binding<Bool> = .constant(false)   // "All controllers are player 1" (ControlLayout.padMerge)
    var keyboardMode: Binding<KeyboardPlayerMode> = .constant(.shared)   // Global DM_KBD_PLAYER mode (ControlLayout.keyboardPlayerMode)
    var inputMonitoringGrantedOverride: Bool? = nil   // Gallery / test override; nil reads InputMonitoringSettings.granted
    var buildFiles: BuildFilesStore? = nil   // Tools: BuildFilesCard (#232)
    var buildingID: UUID? = nil   // the game a build runs for: its build files cannot be removed
    var onBuildFileDetails: (UUID) -> Void = { _ in }   // Details…: the game's Free space sheet, part by part
    var seedCompression: SeedCompressionStore? = nil
    @Binding var category: SettingsCategory
    @AppStorage(ConsolePrompt.defaultsKey) private var consolePromptOn = true   // ConsoleCoordinator.swift
    @AppStorage(ConsolePrompt.startKey) private var startInConsole = false   // ConsoleCoordinator.swift (#336)
    @AppStorage(BuildNotice.defaultsKey) private var notifyBuilds = true   // BuildNotifications.swift
    @AppStorage(ReturnAfterPlay.defaultsKey) private var returnAfterPlay = true   // ReturnAfterPlay.swift
    @AppStorage(MacPreflight.defaultsKey) private var preflightAfterBuild = true   // MacPreflight.swift (#1005)
    @State private var pendingScrollID: String?
    @State private var inputMonitoringGranted = InputMonitoringSettings.granted
    @EnvironmentObject var loc: Localizer

    var body: some View {
        LauncherStickyPageScroll(memoryKey: "settings." + category.rawValue, scrollRequest: $pendingScrollID) {
            CardPageHeading(loc.t("settings.heading"), note: loc.t("settings.note." + category.rawValue))   // each part says what it holds
        } bar: {
            LauncherSegmented(options: SettingsCategory.allCases.map { ($0.rawValue, loc.t($0.labelKey)) }, selection: category.rawValue) {
                category = SettingsCategory(rawValue: $0) ?? .general
            }
            .accessibilityElement(children: .contain).accessibilityLabel(loc.t("settings.heading"))
            .padTarget("set.category", scope: "main", activate: { move(1) }, adjust: { move($0) })
        } content: {
            // the page's notice slot: under the title and the tabs, in the column, scrolling with it (#1458)
            EngineSyncBanner(engine: engine, m: build, inContent: true)
            switch category {
            case .general: general
            case .library: libraryCategory
            case .controls: controls
            case .tools: tools
            }
        }
        .environment(\.launcherSettingsLayout, true)
        .environment(\.launcherSectionTitleFont, DS.Font.headline)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if inputMonitoringGrantedOverride == nil { inputMonitoringGranted = InputMonitoringSettings.granted }
        }
    }

    private func move(_ by: Int) {
        let all = SettingsCategory.allCases
        let at = all.firstIndex(of: category) ?? 0
        category = all[(at + by + all.count) % all.count]
    }

    /// The row for a missing tool opens Tools with the dependency list open and scrolled to.
    private func showTools() {
        category = .tools
        if !dependencies.open { dependencies.toggle() }
        pendingScrollID = "set.deps"
    }

    private func appCard(_ part: AppCard.Part) -> AppCard {
        AppCard(updates: updates, buildRunning: build.running, notify: $notifyBuilds, notifyAvailable: BuildNotice.hasBundleID,
                returnAfterPlay: $returnAfterPlay, preflightAfterBuild: $preflightAfterBuild, onRunSetup: onRunSetup, uninstallPlan: uninstallPlan, part: part)
    }

    @ViewBuilder private var general: some View {
        MissingToolRow(dependencies: dependencies, showTools: showTools)
        appCard(.general)
        PersonalDefaultsCard()
        appCard(.updates)
    }

    @ViewBuilder private var libraryCategory: some View {
        LibraryFoldersCard(library: library, onAddFolder: onChooseLibraryFolder)
        if let saveSettings { GlobalSavesCard(settings: saveSettings) }
        if let players { PlayersCard(players: players) }
    }

    @ViewBuilder private var controls: some View {
        ControlsCard(controlChanges: controlChanges, padMerge: padMerge, keyboardMode: keyboardMode,
                     inputMonitoringGranted: inputMonitoringGrantedOverride ?? inputMonitoringGranted,
                     consolePrompt: $consolePromptOn, startInConsole: $startInConsole,
                     onOpenControls: onOpenControls, onOpenControllers: onOpenControllers,
                     onOpenInputMonitoring: { InputMonitoringSettings.open() },
                     onOpenHomeSettings: HomeButtonSettings.available ? { HomeButtonSettings.open() } : nil)   // HomeButtonSettings.swift (#336)
        if let sticks { StickDeadzoneCard(store: sticks) }
    }

    @ViewBuilder private var tools: some View {
        KeysCard(build: build)
        ToolsCard(repo: repo, engine: engine, dependencies: dependencies, buildRunning: build.running,
                  shellCache: {
                      ShellCacheRow(build: build)
                      BuildCacheRows(build: build)
                      BuildWorkspaceRow(build: build)
                      if let seedCompression {
                          CardDivider()
                          SeedCompressionSettingsRow(store: seedCompression, buildRunning: build.running)
                      }
                  }, builder: {
            // rows of the build tools group, under its last row. Each brings the divider above it.
            UpstreamBuilderRow(build: build)
        }, upstream: UpstreamBuilderRow.offersPicker(build, loc) ? { UpstreamPicker(build: build) } : nil,
           engineRow: UpstreamBuilderRow.engineRow(build, loc)) {
            DiagnosticsButton(report: diagnostics, game: library.selected)
        }
        .id("set.deps")
        if let buildFiles {
            BuildFilesCard(store: buildFiles, buildingID: buildingID, details: onBuildFileDetails)
                .onAppear { buildFiles.refresh(BuildFiles.games(library.games, lang: loc.lang)) }
        }
        appCard(.maintenance)
    }

    private func uninstallPlan() -> Uninstall.Plan {
        Uninstall.plan(home: NSHomeDirectory(), gamesFolder: library.folder, outputFolder: build.outDir,
                       checkouts: [repo.path], defaultsDomain: Bundle.main.bundleIdentifier)
    }
}

/// Settings, Library, "Games folders": one row for each folder the launcher looks for games in, with whether it is connected, and Add
/// folder below. A folder on a drive that is not connected is shown as missing and its games stay in the library. It stays in the app
/// target because it observes `GameLibrary`.
struct LibraryFoldersCard: View {
    @ObservedObject var library: GameLibrary
    let onAddFolder: () -> Void
    @EnvironmentObject var loc: Localizer

    private func stateText(_ state: LibraryRoots.State) -> String {
        switch state {
        case .connected: return loc.t("library.root.connected")
        case .disconnected: return loc.t("library.root.disconnected")
        case .missing: return loc.t("library.root.missing")
        case .covered(let parent): return String(format: loc.t("library.root.covered"), RepoLayout.shortPath(parent))
        }
    }

    private func dot(_ state: LibraryRoots.State) -> Color {
        switch state {
        case .connected: return LauncherPalette.ready
        case .covered: return LauncherPalette.unbuilt
        case .disconnected, .missing: return LauncherPalette.building
        }
    }

    var body: some View {
        CardGroup(loc.t("library.folders"), footnote: loc.t("library.folderHint")) {
            if library.folders.isEmpty {
                CardRow(loc.t("library.folderTitle"), detail: loc.t("library.folderUnset"), dot: LauncherPalette.unbuilt) { EmptyView() }
                CardDivider()
            }
            ForEach(Array(library.folders.enumerated()), id: \.element) { index, root in
                let state = library.rootState(root)
                let name = (root as NSString).lastPathComponent
                // The path in the middle-truncating mono line, then the state in words
                CardRow(name.isEmpty ? root : name, detail: stateText(state), detail2: RepoLayout.shortPath(root), dot: dot(state), help: root) {
                    if library.scanning { DSSpinner() }
                    // the second action of the row: a round icon button before the column, so the column keeps one width
                    Button { library.removeFolder(root) } label: { Image(systemName: "minus") }
                        .buttonStyle(LauncherIconButtonStyle())
                        .help(loc.t("library.removeFolder"))
                        .accessibilityLabel(String(format: loc.t("library.removeFolderNamed"), name))
                        .padTarget("set.removeFolder.\(index)", scope: "main") { library.removeFolder(root) }
                    Button(loc.t("library.rescan")) { library.rescan() }
                        .disabled(library.scanning || state != .connected)
                        .accessibilityLabel(String(format: loc.t("library.rescanFolder"), name))
                        .padTarget("set.rescan.\(index)", scope: "main", enabled: !library.scanning && state == .connected) { if !library.scanning, state == .connected { library.rescan() } }
                }
                CardDivider()
            }
            CardRow(loc.t("library.addFolder")) {
                Button(loc.t("library.addFolderBtn"), action: onAddFolder)
                    .padTarget("set.folder", scope: "main") { onAddFolder() }
            }
        }
    }
}


/// Optional location for intermediate workspaces across the build engines. Finished apps remain in the output folder.
package struct BuildWorkspaceRow: View {
    @ObservedObject var build: BuildStore
    @AppStorage("buildWorkRoot") private var workRoot = ""
    @EnvironmentObject var loc: Localizer
    package init(build: BuildStore) { self.build = build }
    package var body: some View {
        let missing = !workRoot.isEmpty && BuildCacheRoots.unreachable(workRoot)
        CardRow(loc.t("buildWorkspace.row"), detail: loc.t("buildWorkspace.note"),
                detail2: workRoot.isEmpty ? loc.t("buildWorkspace.default") :
                    (missing ? workRoot + " · " + loc.t("buildWorkspace.disconnected") : workRoot)) {
            Button(loc.t("buildWorkspace.choose"), action: chooseFolder).buttonStyle(LauncherSecondaryButtonStyle()).disabled(build.running)
            if !workRoot.isEmpty {
                Button(loc.t("buildWorkspace.reset")) { workRoot = "" }
                    .buttonStyle(LauncherSecondaryButtonStyle()).disabled(build.running)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = workRoot.isEmpty ? nil : URL(fileURLWithPath: workRoot)
        panel.message = loc.t("buildWorkspace.pickMessage"); panel.prompt = loc.t("buildWorkspace.choose")
        if panel.runModal() == .OK, let url = panel.url { workRoot = url.standardizedFileURL.path }
    }
}
