import AppKit
import SwiftUI
import UniformTypeIdentifiers
import NXCore
import NXModel
import NXLauncher

/// The Saves section shared between `LaunchOptionsView` (Saves tab) and `SavesView`:
/// shows save location (Show in Finder / Change / Reset), unified import (folders, `.zip`, JKSV `.zip`, slot dirs, single/multi files),
/// clear exports (folder or JKSV `.zip`), and backups.
struct GameSavesSection: View {
    let game: LibraryGame
    @ObservedObject var settings: SaveSettingsStore
    @ObservedObject var players: PlayerProfileStore
    var support: URL? = nil
    var padScope: String = "launch"
    var chooseFolder: (URL?) -> URL? = CloudSavesCard.openPanel
    var chooseImportURLs: (URL?) -> [URL] = GameSavesSection.openImportPanelURLs
    var chooseImport: ((URL?) -> URL?)? = nil
    var chooseSaveZip: (String) -> URL? = GameSavesSection.saveZipPanel
    var running: @Sendable (String) -> Bool = { SaveTransfer.runningOnMac(titleID: $0) }
    var revealMNGTarget: (MacNativeGamesSaveEngine.SaveTarget) -> Void = MacNativeGamesSaveFinder.reveal
    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var pad: PadFocus
    @State private var result: (text: String, ok: Bool)?
    @State private var importing: SaveImportPlan?
    @State private var busy = false
    @State private var generation: UInt64 = 0

    private var override: SaveGameOverride { settings.game(game.titleID) }
    private var engine: any SaveEngine { SaveEngines.forApp(game.appPath, titleID: game.titleID) }
    private var isExternalMNG: Bool { engine is MacNativeGamesSaveEngine }
    private var isSharedMNG: Bool { engine is MngSharedDmSaveEngine }
    private var effective: SaveLocations.EffectiveSave {
        if let support {
            return SaveLocations.effectiveSave(titleID: game.titleID, appPath: game.appPath, global: settings.global, game: override, support: support, engine: engine)
        }
        return SaveLocations.effectiveSave(titleID: game.titleID, appPath: game.appPath, global: settings.global, game: override, engine: engine)
    }

    private var activePlayerSave: URL {
        players.active.saveFolder(base: effective.path, engine: engine)
    }

    private func revealPlayerSave(baseSave: URL, playerSave: URL) {
        guard engine is DmSaveEngine else {
            reveal(playerSave)
            return
        }
        let profilesSnapshot = players.profiles
        let appPathSnapshot = game.appPath
        let activeSnapshot = players.active
        let reqGen = generation
        let titleID = game.titleID
        Task {
            await Task.detached(priority: .userInitiated) {
                _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profilesSnapshot, active: activeSnapshot, supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: appPathSnapshot))
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            reveal(playerSave)
        }
    }

    var body: some View {
        let _ = settings.revision
        let save = effective
        let playerSave = players.active.saveFolder(base: save.path, engine: engine)
        let managed = engine.managesSavesInLauncher
        let mngTarget = isExternalMNG ? MacNativeGamesSaveEngine.resolveSaveTarget(titleID: game.titleID) : nil
        let shownURL = mngTarget?.displaySaveURL ?? playerSave
        VStack(alignment: .leading, spacing: 10) {
            Text(loc.t("savesloc.localTitle")).font(DS.Font.headline).foregroundStyle(DS.Color.textSecondary).padding(.leading, 2)
            VStack(spacing: 0) {
                CardRow(loc.t("savesloc.folder"), detail: SaveLocationText.shown(shownURL.path), detail2: "", help: shownURL.path) {
                    Button(loc.t("savesloc.show")) {
                        if let mngTarget { revealMNGTarget(mngTarget) } else { revealPlayerSave(baseSave: save.path, playerSave: playerSave) }
                    }
                    .padTarget("saves.show", scope: padScope) {
                        if let mngTarget { revealMNGTarget(mngTarget) } else { revealPlayerSave(baseSave: save.path, playerSave: playerSave) }
                    }
                    if managed {
                        Button(loc.t("savesloc.change")) { change() }
                            .disabled(busy)
                            .padTarget("saves.change", scope: padScope, enabled: !busy) { if !busy { change() } }
                        if override.saveFolder != nil {
                            Button(loc.t("savesloc.reset")) { resetFolder() }
                                .disabled(busy)
                                .accessibilityLabel(String(format: loc.t("savesloc.resetFor"), game.name))
                                .padTarget("saves.reset", scope: padScope, enabled: !busy) { if !busy { resetFolder() } }
                        }
                    }
                }
                if managed {
                    CardDivider()
                    originRow(save)
                    CardDivider()
                    CardRow(loc.t("savesloc.importGroup"), detail: loc.t("savesloc.importUnifiedNote")) {
                        Button(loc.t("savesloc.importButtonLong")) { pickImport(into: playerSave, baseSave: save.path) }
                            .disabled(busy)
                            .padTarget("saves.import", scope: padScope, enabled: !busy) { if !busy { pickImport(into: playerSave, baseSave: save.path) } }
                    }
                    CardDivider()
                    CardRow(loc.t("savesloc.exportGroup"), detail: loc.t("savesloc.exportUnifiedNote")) {
                        Button(loc.t("savesloc.exportFolder")) { export(playerSave, baseSave: save.path) }
                            .disabled(busy)
                            .padTarget("saves.export", scope: padScope, enabled: !busy) { if !busy { export(playerSave, baseSave: save.path) } }
                        Button(loc.t("savesloc.exportZip")) { exportJKSV(playerSave, baseSave: save.path) }
                            .disabled(busy)
                            .padTarget("saves.exportZip", scope: padScope, enabled: !busy) { if !busy { exportJKSV(playerSave, baseSave: save.path) } }
                    }
                    if let backups = backupsFolder(playerSave) {
                        CardDivider()
                        CardRow(loc.t("saves.backups"), detail: SaveLocationText.shown(backups.path), help: backups.path) {
                            Button(loc.t("saves.backups")) { reveal(backups) }
                                .padTarget("saves.backups", scope: padScope) { reveal(backups) }
                        }
                    }
                    if let secondary = secondaryPlayer {
                        CardDivider()
                        let noteKey = engine is DmSaveEngine ? "savesloc.secondaryNativeNote" : "savesloc.secondaryNote"
                        CardRow(String(format: loc.t("savesloc.secondary"), secondary), detail: loc.t(noteKey), dot: engine is DmSaveEngine ? LauncherPalette.ready : LauncherPalette.building) {}
                    }
                }
            }
            .buttonStyle(LauncherSecondaryButtonStyle())
            .background(LauncherPalette.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(LauncherPalette.cardBorder))
            if !managed {
                if isExternalMNG {
                    Text(loc.t("mng.saves.externalNote"))
                        .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                        .padding(.leading, 2).fixedSize(horizontal: false, vertical: true)
                }
            } else if busy {
                HStack(spacing: DS.Space.xs) {
                    ProgressView().controlSize(.small)
                    Text(loc.t("cloud.sync.syncing")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                }
                .padding(.leading, 2)
            } else if let result {
                Text(result.text).font(DS.Font.callout).foregroundStyle(result.ok ? DS.Color.textSecondary : CloudSavesCard.attention)
                    .padding(.leading, 2).fixedSize(horizontal: false, vertical: true)
            } else if isSharedMNG {
                Text(loc.t("mng.saves.sharedNote"))
                    .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .padding(.leading, 2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .preference(key: SaveWorkInProgress.self, value: busy)
        .onChange(of: game.titleID) { _ in
            generation &+= 1
            busy = false
            importing = nil
            result = nil
        }
        .onChange(of: importing != nil) { open in
            pad.scope = open ? "saveimport" : padScope
        }
        .sheet(item: $importing) { plan in
            SaveImportSheet(
                gameName: game.displayName(loc.lang),
                plan: plan,
                target: playerSave.path,
                cancel: { importing = nil },
                confirm: { chosenPlan, mode, allowMismatch in
                    performImport(chosenPlan, mode: mode, allowTitleIDMismatch: allowMismatch, into: playerSave, baseSave: save.path)
                }
            )
            .environmentObject(loc)
            .environmentObject(pad)
            .launcherDropdownHost()
        }
    }

    /// Where the folder comes from: the usual place, the library folder, the setting for all games, or this game's own.
    private func originRow(_ save: SaveLocations.EffectiveSave) -> some View {
        let (text, dot): (String, Color) = {
            switch save.source {
            case .standard: return (loc.t("savesloc.usual"), LauncherPalette.unbuilt)
            case .libraryFolder: return (loc.t("savesloc.library"), LauncherPalette.unbuilt)
            case .global: return (loc.t("savesloc.fromGlobal"), LauncherPalette.ready)
            case .game: return (loc.t("savesloc.fromGame"), LauncherPalette.ready)
            case .fallback: return (loc.t("savesloc.fallback"), LauncherPalette.building)
            }
        }()
        return CardRow(text, detail: save.source == .game || save.source == .global ? loc.t("savesloc.copyNote") : "", dot: dot) {}
    }

    private var secondaryPlayer: String? {
        players.active.isDefault ? nil : players.displayName(players.active)
    }

    private func backupsFolder(_ save: URL) -> URL? {
        let folder = URL(fileURLWithPath: save.path + "-backups")
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    private func reveal(_ url: URL) {
        let target = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    // ---- changes ----

    /// A new folder for this game: the save is copied there, the old folder stays, nothing is overwritten and nothing moves while the game runs.
    private func change() {
        guard !busy else { return }
        let old = effective.path
        guard let picked = chooseFolder(old.deletingLastPathComponent()) else { return }
        let target = picked.appendingPathComponent("save", isDirectory: true)
        let titleID = game.titleID
        let gameName = game.displayName(loc.lang)
        let runningCheck = running
        let currentOverride = override
        generation &+= 1
        let reqGen = generation
        busy = true
        result = nil

        Task {
            let outcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    _ = try SaveMigration.copy(from: old, to: target, gameRunning: runningCheck(titleID))
                    return .success(())
                } catch SaveMigration.Failure.sourceMissing {
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            busy = false
            switch outcome {
            case .success:
                var value = currentOverride
                value.saveFolder = target.path
                settings.setGame(titleID, value)
                result = (loc.t("savesloc.changed"), true)
            case .failure(let failure as SaveMigration.Failure):
                result = (message(failure, gameName: gameName), false)
            case .failure(let error):
                result = (error.localizedDescription, false)
            }
        }
    }

    private func resetFolder() {
        guard !busy else { return }
        guard !running(game.titleID) else { result = (String(format: loc.t("saves.running"), game.name), false); return }
        var value = override
        value.saveFolder = nil
        settings.setGame(game.titleID, value)   // the files stay where they are: they are the old folder's, not deleted
        result = (loc.t("savesloc.resetDone"), true)
    }

    private func message(_ failure: SaveMigration.Failure, gameName: String) -> String {
        switch failure {
        case .gameRunning: return String(format: loc.t("saves.running"), gameName)
        case .destinationNotEmpty: return loc.t("savesloc.notEmpty")
        case .volumeCannotHoldSaves: return loc.t("savesloc.volume")
        case .sourceMissing: return loc.t("savesloc.none")
        }
    }

    // ---- unified import & export ----

    private func pickImport(into save: URL, baseSave: URL) {
        guard !busy else { return }
        guard !running(game.titleID) else { result = (String(format: loc.t("saves.running"), game.name), false); return }
        let urls: [URL]
        if let chooseImport {
            urls = chooseImport(nil).map { [$0] } ?? []
        } else {
            urls = chooseImportURLs(nil)
        }
        guard !urls.isEmpty else { return }
        previewImport(urls, into: save, baseSave: baseSave)
    }

    private func previewImport(_ urls: [URL], into save: URL, baseSave: URL) {
        let titleID = game.titleID
        let gameName = game.displayName(loc.lang)
        let isDm = engine is DmSaveEngine
        let profilesSnapshot = players.profiles
        let appPathSnapshot = game.appPath
        let activeSnapshot = players.active
        generation &+= 1
        let reqGen = generation
        busy = true
        result = nil

        Task {
            let outcome: Result<SaveImportPlan, Error> = await Task.detached(priority: .userInitiated) {
                if isDm {
                    _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profilesSnapshot, active: activeSnapshot, supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: appPathSnapshot))
                }
                do {
                    return .success(try SaveImport.preview(urls, expectedTitleID: titleID, into: save, allowTitleIDMismatch: true))
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            busy = false
            switch outcome {
            case .success(let plan):
                importing = plan
            case .failure(let failure as SaveImportFailure):
                result = (importFailureMessage(failure, gameName: gameName), false)
            case .failure(let error):
                result = (String(format: loc.t("saves.failed"), error.localizedDescription), false)
            }
        }
    }

    private func performImport(_ plan: SaveImportPlan, mode: SaveImportMode, allowTitleIDMismatch: Bool, into save: URL, baseSave: URL) {
        guard !busy else { return }
        importing = nil
        let titleID = game.titleID
        let gameName = game.displayName(loc.lang)
        let appPath = game.appPath
        let globalSettings = settings.global
        let gameOverride = override
        let runningCheck = running
        let isDm = engine is DmSaveEngine
        let profilesSnapshot = players.profiles
        let appPathSnapshot = game.appPath
        let activeSnapshot = players.active
        generation &+= 1
        let reqGen = generation
        busy = true
        result = nil

        Task {
            let outcome: Result<URL?, Error> = await Task.detached(priority: .userInitiated) {
                if isDm {
                    _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profilesSnapshot, active: activeSnapshot, supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: appPathSnapshot))
                }
                do {
                    let isRunningNow = runningCheck(titleID)
                    let backup = try SaveImport.execute(
                        plan,
                        into: save,
                        mode: mode,
                        gameRunning: isRunningNow,
                        allowTitleIDMismatch: allowTitleIDMismatch
                    )
                    return .success(backup)
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            busy = false
            switch outcome {
            case .success(let backup):
                settings.notifySaveChanged()
                let text = backup.map { String(format: loc.t("savesloc.imported"), SaveLocationText.shown($0.path)) }
                    ?? loc.t("savesloc.importedFresh")
                let cloudOn = SaveLocations.effectiveCloud(
                    global: globalSettings,
                    game: gameOverride,
                    own: GameCloudSaves(titleID: titleID, appPath: appPath).setting
                ).isOn
                result = (cloudOn ? text + " " + loc.t("savesloc.importedCloud") : text, true)
            case .failure(let failure as SaveImportFailure):
                result = (importFailureMessage(failure, gameName: gameName), false)
            case .failure(let error):
                result = (String(format: loc.t("saves.failed"), error.localizedDescription), false)
            }
        }
    }

    private func export(_ save: URL, baseSave: URL) {
        guard !busy else { return }
        guard let url = chooseFolder(nil) else { return }
        let titleID = game.titleID
        let isDm = engine is DmSaveEngine
        let profilesSnapshot = players.profiles
        let appPathSnapshot = game.appPath
        let activeSnapshot = players.active
        generation &+= 1
        let reqGen = generation
        busy = true
        result = nil

        Task {
            let outcome: Result<(folder: URL, files: Int), Error> = await Task.detached(priority: .userInitiated) {
                if isDm {
                    _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profilesSnapshot, active: activeSnapshot, supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: appPathSnapshot))
                }
                do {
                    return .success(try SaveArchive.export(save: save, titleID: titleID, to: url))
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            busy = false
            switch outcome {
            case .success(let done):
                result = (String(format: loc.t("savesloc.exported"), done.files, SaveLocationText.shown(done.folder.path)), true)
                NSWorkspace.shared.activateFileViewerSelecting([done.folder])
            case .failure(SaveArchive.Failure.nothingToExport):
                result = (loc.t("savesloc.nothingToExport"), false)
            case .failure(SaveArchive.Failure.destinationInsideSave):
                result = (loc.t("savesloc.insideSave"), false)
            case .failure(let error):
                result = (String(format: loc.t("saves.failed"), error.localizedDescription), false)
            }
        }
    }

    private func exportJKSV(_ save: URL, baseSave: URL) {
        guard !busy else { return }
        let suggested = "\(game.name) [\(game.titleID.uppercased())].zip"
        guard let url = chooseSaveZip(suggested) else { return }
        let titleID = game.titleID
        let gameName = game.displayName(loc.lang)
        let isDm = engine is DmSaveEngine
        let profilesSnapshot = players.profiles
        let appPathSnapshot = game.appPath
        let activeSnapshot = players.active
        generation &+= 1
        let reqGen = generation
        busy = true
        result = nil

        Task {
            let outcome: Result<(file: URL, files: Int), Error> = await Task.detached(priority: .userInitiated) {
                if isDm {
                    _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profilesSnapshot, active: activeSnapshot, supportsNicknames: AccountUsersRegistry.engineSupportsV2(appPath: appPathSnapshot))
                }
                do {
                    return .success(try JKSVArchive.export(save: save, titleID: titleID, to: url))
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == reqGen, game.titleID == titleID else { return }
            busy = false
            switch outcome {
            case .success(let done):
                result = (String(format: loc.t("savesloc.exportedZip"), done.files, SaveLocationText.shown(done.file.path)), true)
                NSWorkspace.shared.activateFileViewerSelecting([done.file])
            case .failure(let failure as JKSVArchive.Failure):
                result = (jksvFailureMessage(failure, gameName: gameName), false)
            case .failure(let error):
                result = (String(format: loc.t("saves.failed"), error.localizedDescription), false)
            }
        }
    }

    private func importFailureMessage(_ failure: SaveImportFailure, gameName: String) -> String {
        switch failure {
        case .gameRunning:
            return String(format: loc.t("saves.running"), gameName)
        case .pendingPullJournal:
            return loc.t("cloud.sync.pendingPull")
        case .volumeCannotHoldSaves:
            return loc.t("savesloc.volume")
        case .titleIDMismatch(let expected, let found):
            return String(format: loc.t("savesloc.jksvWrongGame"), found, expected)
        case .quotaExceeded:
            return loc.t("savesloc.jksvQuota")
        case .unsafePath, .symlinkNotAllowed:
            return loc.t("savesloc.jksvUnsafe")
        case .invalidArchive:
            return loc.t("savesloc.jksvInvalid")
        case .multipleArchivesNotAllowed:
            return loc.t("savesloc.multipleZips")
        case .nothingToImport:
            return loc.t("savesloc.nothingToImport")
        }
    }

    private func jksvFailureMessage(_ failure: JKSVArchive.Failure, gameName: String) -> String {
        switch failure {
        case .gameRunning:
            return String(format: loc.t("saves.running"), gameName)
        case .pendingPullJournal:
            return loc.t("cloud.sync.pendingPull")
        case .volumeCannotHoldSaves:
            return loc.t("savesloc.volume")
        case .titleIDMismatch(let expected, let found):
            return String(format: loc.t("savesloc.jksvWrongGame"), found, expected)
        case .quotaExceeded:
            return loc.t("savesloc.jksvQuota")
        case .unsafePath, .symlinkNotAllowed:
            return loc.t("savesloc.jksvUnsafe")
        case .invalidArchive:
            return loc.t("savesloc.jksvInvalid")
        case .nothingToImport:
            return loc.t("savesloc.nothingToImport")
        case .nothingToExport:
            return loc.t("savesloc.nothingToExport")
        case .destinationInsideSave:
            return loc.t("savesloc.insideSave")
        }
    }

    /// Unified import panel: allows folders, `.zip` archives, and any regular files (including extensionless files like Stardew Valley saves).
    static func openImportPanelURLs(_ start: URL?) -> [URL] {
        let panel = openImportPanelConfigured(start)
        return panel.runModal() == .OK ? panel.urls : []
    }

    /// Builds the configured `NSOpenPanel` for unified save selection (exposed for regression testing).
    static func openImportPanelConfigured(_ start: URL?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = []
        panel.directoryURL = start
        return panel
    }

    static func saveZipPanel(_ suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

enum SaveLocationText {
    static func shown(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}

/// Keep the Options sheet and the active transfer alive while a save operation is in progress.
struct SaveWorkInProgress: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}
