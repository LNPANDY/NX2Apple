import AppKit
import Foundation
import NXCore
import NXLauncher

/// What Play starts a Mac game with, in one place: the desktop launcher's Play button and the console mode both use it, so a
/// game gets the same environment from either (the saved choices for an app that does not read them itself, the mods, the Controls
/// page's layout for older builds, shared saved maps for capable builds, DM_PAD_MERGE, DM_SCREEN and DM_LAUNCHER=0). Console mode plays on a TV-sized screen with a controller, so it asks for
/// `fullscreen`, which forces DM_FULLSCREEN on whatever the game's Display setting says, and `homeMenu`, the Home menu's way back to it (#952).
enum GameStart {
    @MainActor static func environment(for game: LibraryGame, library: GameLibrary, controls: ControlLayout, repo: String,
                                       labels: (String) -> String, lang: Lang = Lang.initial(), fullscreen: Bool = false, player: PlayerProfile? = nil,
                                       allPlayers: [PlayerProfile]? = nil,
                                       saves: (global: SaveGlobalSettings, game: SaveGameOverride)? = nil,
                                       sticks: StickDeadzoneSettings? = nil, homeMenu: Bool = false, launcherBundleID: String? = Bundle.main.bundleIdentifier,
                                       screen: NSScreen? = NSApp?.keyWindow?.screen ?? NSScreen.main,
                                       defaults: UserDefaults = .standard) -> [String: String] {
        library.migrateLaunchOptions()
        CloudSavesMigration.run()   // before the app reads its env.txt: DM_SAVE_SYNC=icloud keeps the folder the iPhone app uses
        let settings = game.desktopSettings(repo: repo, labels: labels) ?? []
        let current = LauncherView.resolvedLaunchGame(game, in: library.games)
        let selection = LaunchSelection(game: current, rows: settings, personal: .load(library.defaults))
        // Only a real launch imports the global maps into this game's preferences.
        let mappings = SavedChoices.appReadsControllerMappings(app: game.appPath) ? game.controllerPreferences() : nil
        var environment = resolve(selection, settings: settings, library: library, controls: controls, labels: labels, lang: lang,
                                  fullscreen: fullscreen, sticks: sticks, homeMenu: homeMenu, launcherBundleID: launcherBundleID,
                                  screen: screen, defaults: defaults, mappings: mappings).environment
        // The global setup and this game's own choices (SaveLocation.swift): a save folder and a cloud folder, under the names of
        // the app's engine (SaveEngine.swift). Engines whose saves are outside launcher management (MNG, S2Arm) receive neither DM_SAVE nor DM_SAVE_SYNC.
        let engine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
        if engine.managesSavesInLauncher {
            var base = SaveTransfer.macSave(titleID: game.titleID, appPath: game.appPath, engine: engine).save
            if let saves {
                let own = GameCloudSaves(titleID: game.titleID, appPath: game.appPath).setting
                let save = SaveLocations.effectiveSave(titleID: game.titleID, appPath: game.appPath, global: saves.global, game: saves.game, engine: engine)
                let cloud = SaveLocations.effectiveCloud(global: saves.global, game: saves.game, own: own)
                let saveEnv = SaveLocations.environment(save: save, cloud: cloud, engine: engine)
                if let folder = saveEnv[engine.saveKey] { try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
                environment.merge(saveEnv) { $1 }
                base = save.path
            }
            // Native multi-user sync + legacy save migration for nxnative (`DM_USER` + `<DM_SAVE>.users`);
            // non-DmSaveEngine engines keep per-player isolated save folders.
            if let player {
                if engine is DmSaveEngine {
                    _ = PlayerSaveMigration.syncUsersAndMigrate(
                        baseSave: base,
                        profiles: allPlayers ?? [player],
                        active: player,
                        supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: game.appPath)
                    )
                }
                let playerEnv = player.environment(base: base, existing: environment, engine: engine)
                if let save = playerEnv[engine.saveKey] { try? FileManager.default.createDirectory(atPath: save, withIntermediateDirectories: true) }
                environment.merge(playerEnv) { $1 }
            }
        }
        return environment
    }

    /// Shared by desktop, console and the draft. With no mapping importer this only reads inputs.
    @MainActor static func resolve(_ selection: LaunchSelection, settings: [LaunchSetting], library: GameLibrary,
                                   controls: ControlLayout?, labels: (String) -> String, lang: Lang = Lang.initial(),
                                   fullscreen: Bool = false, sticks: StickDeadzoneSettings? = nil, homeMenu: Bool = false,
                                   launcherBundleID: String? = Bundle.main.bundleIdentifier,
                                   screen: NSScreen? = NSScreen.main,
                                   defaults: UserDefaults = .standard, mappings: ControllerPreferences? = nil,
                                   support: URL? = nil) -> LaunchResolution {
        let game = selection.game
        let overrides = game.launchEnvironment(settings).merging(game.controllerLaunchOverrides) { _, manual in manual }
        let sharedMaps = mappings != nil || SavedChoices.appReadsControllerMappings(app: game.appPath)
        let savingEnabled = sharedMaps && game.controllerSavingEnabled(environment: overrides, support: support)
        // nxkit's host reads no DM_ROMFS_OVERLAY or DM_KBD_PLAYER: an app it built starts without the mods or Mac keyboard player mode
        let isNxkit = NxkitLaunch.isNxkit(app: game.appPath)
        // MacNativeGames installs its own version-specific mods. Leave its mod paths to the app.
        let mods = isNxkit || game.isMacNativeGamesBuild ? [] : GameMod.list(in: GameMod.folder(for: game, library: library.folder), titleID: game.titleID)
        var controlEnv = controls?.environment ?? [:]
        // A capable host reads its imported maps itself. A preview must predict that handoff
        // without running launchControls, which would write both the maps and an import marker.
        if mappings == nil && savingEnabled {
            controlEnv.removeValue(forKey: "DM_KEYMAP")
            controlEnv.removeValue(forKey: "DM_PAD_MAP")
        }
        if isNxkit || controls?.padMerge == true || selection.hasKeyboardChoice(in: settings) {
            controlEnv.removeValue(forKey: "DM_KBD_PLAYER")
        }
        var environment = game.startEnvironment(controls: controlEnv, settings: settings, mods: mods,
                                                appReadsStore: SavedChoices.appReadsStore(app: game.appPath),
                                                controllerStore: mappings, savingEnabled: savingEnabled, saved: selection.saved)
        if fullscreen, settings.contains(where: { $0.env == "DM_FULLSCREEN" }) { environment["DM_FULLSCREEN"] = "1" }
        let preferred = defaults.string(forKey: GameDisplay.defaultsKey) ?? ""
        let display = GameDisplay.displayID(savedUUID: preferred, launcher: screen, screens: NSScreen.screens)
        if let id = display {
            environment["DM_SCREEN"] = String(id)
        }
        environment["DM_HOME_QUIT_TEXT"] = HomeButtonHint.promptText(gameName: game.displayName(lang), labels: labels, homeMenu: homeMenu)   // the game's Home button quit prompt in the launcher's language (#336)
        if !isNxkit {
            environment.merge(MacMenuText.environment(lang: lang)) { $1 }
        }
        // Console mode's game: the Home menu's Back to console mode, which pauses it in the background (#952). The desktop's Play passes none.
        if homeMenu { environment.merge(HomeButtonHint.homeMenuEnvironment(launcherBundleID: launcherBundleID)) { $1 } }
        if let sticks { environment.merge(sticks.environment) { _, own in own } }
        // An app nxkit built reads nxkit's names only: full screen from console mode (the player's own choice is its NXKIT_FULLSCREEN
        // row, a saved choice the host reads itself), the screen, the Home button's texts and the Controls page's maps. From console
        // mode it opens over the console (overlay): the Starting screen is its loading screen and Quit fades it out with the console
        // right under it. Its Home menu has Resume and Quit: no launcher is named, so it has no Back to console mode
        if isNxkit {
            let nxkit = NxkitLaunch.environment(fullscreen: fullscreen || environment["DM_FULLSCREEN"] == "1",
                                                displayID: environment["DM_SCREEN"].flatMap(UInt32.init),
                                                homeText: environment["DM_HOME_QUIT_TEXT"],
                                                overlay: homeMenu)
            environment.merge(nxkit) { $1 }
            environment.merge(NxkitLaunch.controlMaps(environment)) { $1 }
        }   // DM_STICK_DEADZONE_L / _R: off adds nothing
        return LaunchResolution(selection, rows: settings, environment: environment, fullscreen: fullscreen,
                                nxkit: isNxkit, support: support)
    }

    /// Whether the game explicitly saved its own non-default `DM_KBD_PLAYER` choice (which takes precedence over the launcher global mode).
    static func hasExplicitKeyboardPlayerChoice(store: SavedChoices, game: LibraryGame) -> Bool {
        if let saved = (store.raw("DM_KBD_PLAYER") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty, saved != KeyboardPlayerMode.shared.rawValue {
            return true
        }
        if let manual = game.launchOptions["DM_KBD_PLAYER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !manual.isEmpty {
            return true
        }
        return false
    }

    /// The display the game's window should open on: the launcher window's screen (front_mac.m DM_SCREEN reads this NSScreenNumber).
    static func displayID(of screen: NSScreen?) -> UInt32? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Tracks armed Mac cheat sessions by process ID and generation token: disarms after 30 s of stable play
/// (or on a >= 30 s exit), and trips the crash fuse if the game exits within 30 s.
@MainActor final class CheatFuseMonitor {
    static let shared = CheatFuseMonitor()

    struct PendingArm {
        let token: UInt64
        let files: CheatFiles
        let buildID: String
        let appURL: URL
        let startedAt: Date
    }

    private struct ActiveSession {
        let token: UInt64
        let files: CheatFiles
        let buildID: String
        let appURL: URL
        let startedAt: Date
        let timer: Task<Void, Never>
    }

    private let isProcessAlive: (Int32, URL) -> Bool
    private var nextToken: UInt64 = 0
    private var sessions: [Int32: ActiveSession] = [:]

    init(isProcessAlive: @escaping (Int32, URL) -> Bool = CheatFuseMonitor.defaultIsProcessAlive) {
        self.isProcessAlive = isProcessAlive
    }

    static func defaultIsProcessAlive(pid: Int32, appURL: URL) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        guard let runningURL = app.bundleURL?.standardizedFileURL else { return false }
        return runningURL == appURL.standardizedFileURL
    }

    /// Recovers any leftover armed receipt from a prior crash, then arms the new Mac launch if cheats will run.
    func prepareAndArm(for game: LibraryGame, shellRoot: String = "", support: URL? = nil, now: Date = Date()) -> PendingArm? {
        let files = support.map { CheatFiles(titleID: game.titleID, support: $0) } ?? CheatFiles(titleID: game.titleID)
        if !SaveTransfer.runningOnMac(titleID: game.titleID) {
            files.recoverIfArmed(now: now)
        }
        let buildID = CheatFiles.buildID(appPath: game.appPath, iosAppPath: game.iosAppPath, titleID: game.titleID, shellRoot: shellRoot)
        guard let armed = files.armBeforeLaunch(buildID: buildID, now: now) else { return nil }
        nextToken &+= 1
        return PendingArm(
            token: nextToken,
            files: files,
            buildID: armed.buildID,
            appURL: URL(fileURLWithPath: game.appPath).standardizedFileURL,
            startedAt: now
        )
    }

    /// Cancels an armed receipt if LaunchServices failed to start the game process.
    func abort(_ pending: PendingArm?) {
        guard let pending else { return }
        if let armed = pending.files.readArmed(), armed.buildID == pending.buildID {
            try? FileManager.default.removeItem(at: pending.files.armedFile)
        }
    }

    /// Binds an armed receipt to the launched process ID and schedules automatic disarm after `delaySeconds`.
    func didStart(pid: Int32, pending: PendingArm?, delaySeconds: TimeInterval = CheatFiles.fuseDisarmSeconds) {
        guard let pending else { return }
        sessions[pid]?.timer.cancel()
        let token = pending.token
        let timer = Task { [weak self] in
            let ns = UInt64(max(0, delaySeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self, let active = self.sessions[pid], active.token == token else { return }
            guard self.isProcessAlive(pid, active.appURL) else { return }
            active.files.disarmAndRecordStable(expectedBuildID: active.buildID)
            self.sessions.removeValue(forKey: pid)
        }
        sessions[pid] = ActiveSession(
            token: token,
            files: pending.files,
            buildID: pending.buildID,
            appURL: pending.appURL,
            startedAt: pending.startedAt,
            timer: timer
        )
    }

    /// Resolves a tracked process exit: disarms as stable at >= threshold, otherwise trips the fuse.
    @discardableResult
    func didExit(pid: Int32, threshold: TimeInterval = CheatFiles.fuseDisarmSeconds, now: Date = Date()) -> CheatFiles.TrippedReceipt? {
        guard let active = sessions.removeValue(forKey: pid) else { return nil }
        active.timer.cancel()
        let elapsed = now.timeIntervalSince(active.startedAt)
        return active.files.handleProcessExit(elapsed: elapsed, threshold: threshold, now: now)
    }
}
