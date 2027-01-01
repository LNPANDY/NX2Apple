import SwiftUI
import AppKit
import NXCore
import NXModel
import NXLauncher

/// The desktop's sheets and dialogs in the state gallery and the design captures (GalleryScene.sheet), each step and state of
/// each one, drawn on the fixture stores. A sheet is drawn at the size it takes (`size` nil): as wide as its frame and as high as
/// its content, exactly as it opens over the launcher. A sheet that scrolls keeps its own fixed size.
enum GallerySheet: String, CaseIterable {
    case deleteGame, deleteGameSaves, deleteGameNothing, deleteGameMeasuring
    case removeGame
    case controllersSheet
    case controlsSheet, controlsDiscard
    case cloudFetching, cloudFetchingLong, cloudChoose, cloudChosen, cloudUnreadable, cloudSyncConflict
    case freeSpace, freeSpaceMeasuring, freeSpaceConfirm, buildFilesRemove
    case confirmUninstall, confirmEngineChannel, confirmStaleFrameworks, confirmBuildAnyway, confirmRemovePlayer
    case confirmCancelQueue, confirmCancelDraft, confirmTestedValues, confirmModBuild
    case rename, renameCustom, buildSelected, buildSelectedEmpty, supportedGames, supportedGamesExpanded
    case batchRefresh, batchRefreshEmpty, imgGuide, imgGuideNoPackage, rebuildMode, refreshCompletion
    case saves, saveImport, saveImportMismatch, saveImportSnapshots
    case skippedItems, appUpdate, playerName, playerRename, buildSteps, sendSelectedDevice, shellCopy
    case cheats, cheatsFetchPreview, cheatSlipsToken, amiibo, invalidXcode
    case activityLog, activityLogEmpty
    case seedCompressionPrompt, seedCompressionProgress, seedCompressionDone, seedCompressionDonePartial, seedCompressionDoneStopped
    case mngSaveMigration
    case queueEdit

    var title: String {
        switch self {
        case .deleteGame: return "Delete game"
        case .deleteGameSaves: return "Delete game: with saves"
        case .deleteGameNothing: return "Delete game: nothing on this Mac"
        case .deleteGameMeasuring: return "Delete game: measuring"
        case .removeGame: return "Remove from library"
        case .controllersSheet: return "Controllers"
        case .controlsSheet: return "Keyboard controls"
        case .controlsDiscard: return "Keyboard controls: discard changes"
        case .cloudFetching: return "Cloud save: fetching"
        case .cloudFetchingLong: return "Cloud save: fetching, long"
        case .cloudChoose: return "Cloud save: choose"
        case .cloudChosen: return "Cloud save: one chosen"
        case .cloudUnreadable: return "Cloud save: unreadable"
        case .cloudSyncConflict: return "Cloud sync: conflict"
        case .freeSpace: return "Free space"
        case .freeSpaceMeasuring: return "Free space: measuring"
        case .freeSpaceConfirm: return "Free space: confirm"
        case .buildFilesRemove: return "Remove build files"
        case .confirmUninstall: return "Uninstall the app"
        case .confirmEngineChannel: return "Switch the engine channel"
        case .confirmStaleFrameworks: return "Build installed games again"
        case .confirmBuildAnyway: return "Build anyway"
        case .confirmRemovePlayer: return "Remove a player"
        case .confirmCancelQueue: return "Cancel the queue"
        case .confirmCancelDraft: return "Cancel a build draft"
        case .confirmModBuild: return "Build a mod"
        case .confirmTestedValues: return "Use tested values"
        case .rename: return "Rename"
        case .renameCustom: return "Rename: own name set"
        case .buildSelected: return "Build selected games"
        case .buildSelectedEmpty: return "Build selected games: none"
        case .supportedGames: return "Supported games"
        case .supportedGamesExpanded: return "Supported games: notes open"
        case .batchRefresh: return "Refresh games: fast and full"
        case .batchRefreshEmpty: return "Refresh games: nothing to refresh"
        case .imgGuide: return "Game data for iOS missing"
        case .imgGuideNoPackage: return "Game data for iOS missing: no package"
        case .rebuildMode: return "Rebuild options: seed and .img"
        case .refreshCompletion: return "Refresh complete: per-game img status"
        case .saves: return "Saves: Mac and iPhone"
        case .saveImport: return "Import a save"
        case .saveImportMismatch: return "Import a save: Title ID mismatch"
        case .saveImportSnapshots: return "Import a save: multiple backups"
        case .skippedItems: return "Skipped files"
        case .appUpdate: return "App update"
        case .playerName: return "New player"
        case .playerRename: return "Rename a player"
        case .buildSteps: return "Build steps"
        case .sendSelectedDevice: return "Send game data: no shared app"
        case .shellCopy: return "Copy game data: USB link speed"
        case .cheats: return "Cheats: no files yet"
        case .cheatsFetchPreview: return "Cheats: online comparison preview"
        case .cheatSlipsToken: return "Cheats: CheatSlips API token"
        case .amiibo: return "Amiibo: compatible library"
        case .invalidXcode: return "Chosen app is not Xcode"
        case .activityLog: return "Activity Log: a game open"
        case .activityLogEmpty: return "Activity Log: no play history"
        case .seedCompressionPrompt: return "Seed compression: prompt"
        case .seedCompressionProgress: return "Seed compression: progress"
        case .seedCompressionDone: return "Seed compression: completed"
        case .seedCompressionDonePartial: return "Seed compression: partial"
        case .seedCompressionDoneStopped: return "Seed compression: stopped"
        case .mngSaveMigration: return "MNG shared save: migration"
        case .queueEdit: return "Edit queued build"
        }
    }

    /// nil: the sheet's own size (its width, its content's height). A sheet with a scrolling list has a fixed one.
    var size: CGSize? {
        switch self {
        case .controlsSheet: return CGSize(width: 600, height: 700)
        case .freeSpace, .freeSpaceMeasuring: return CGSize(width: 560, height: 690)
        case .buildSelected, .buildSelectedEmpty: return CGSize(width: 680, height: 720)
        case .supportedGames, .supportedGamesExpanded, .batchRefresh: return CGSize(width: 680, height: 720)
        case .saves: return CGSize(width: 640, height: 700)
        case .buildSteps: return CGSize(width: 600, height: 440)
        case .cheats: return CGSize(width: 600, height: 700)
        case .cheatsFetchPreview: return CGSize(width: 640, height: 720)
        case .amiibo: return CGSize(width: 660, height: 760)
        case .activityLog: return CGSize(width: ActivityLogSheet.width, height: 780)
        case .sendSelectedDevice: return CGSize(width: 680, height: 720)
        case .queueEdit: return CGSize(width: 660, height: 680)
        default: return nil
        }
    }
}

extension GalleryFixtures {
    /// The example of what the Delete sheet lists: every part a built game can have, with sizes, no files.
    private func deletionPlan(_ game: LibraryGame) -> GameDeletion {
        let out = "/Volumes/Games/" + game.name, id = game.titleID
        return GameDeletion(titleID: id, items: [
            .init(kind: .macApp, paths: [out + "/\(game.name).app"], bytes: 14_600_000_000),
            .init(kind: .ipa, paths: [out + "/\(id).ipa"], bytes: 380_000_000),
            .init(kind: .archive, paths: [out + "/games/\(id)"], bytes: 11_200_000_000),
            .init(kind: .shellFramework, paths: [], bytes: 0),
            .init(kind: .buildFolder, paths: [out + "/\(id)_build/extract"], bytes: 18_900_000_000),
            .init(kind: .log, paths: [out + "/log/\(id).log"], bytes: 2_400_000)],
            saves: .init(kind: .saves, paths: [out + "/save/\(id)"], bytes: 1_200_000), shellRoot: "/Volumes/Games/NX2Apple-shell")
    }

    /// A build folder as the Free space sheet measures it: example sizes, no files.
    private func survey(_ game: LibraryGame) -> BuildFolderSurvey {
        BuildFolderSurvey(folder: "/Volumes/Games/\(game.name)/\(game.titleID)_build",
                          sizes: [.extracted: 9_800_000_000, .shaders: 5_850_000_000, .oldShaders: 4_400_000_000, .xcode: 2_100_000_000, .caches: 610_000_000],
                          kept: 48_000_000,
                          oldShaders: [OldShaderVersion(name: "b-157e1b96c8da", bytes: 2_100_000_000), OldShaderVersion(name: "b-a78f966a7b38", bytes: 2_300_000_000)])
    }

    private func cloudGate(_ step: CloudSaveStep, titleID: String) -> CloudSaveGate {
        let gate = CloudSaveGate()
        gate.step = step
        gate.qaTitleID = titleID
        return gate
    }

    func sheetView(_ sheet: GallerySheet, stores: LauncherStores, library: GameLibrary, controls: ControlLayout) -> AnyView {
        let game = library.games.first ?? LibraryGame(titleID: catalog[0].titleID, name: catalog[0].name)
        let name = game.displayName(lang)
        let t = stores.localizer.t
        func confirm(_ title: String, subtitle: String = "", note: String = "", cancel: String = "saves.cancel",
                     _ action: String, destructive: Bool = true) -> AnyView {
            AnyView(LauncherConfirmSheet(title: title, subtitle: subtitle, note: note, cancelTitle: t(cancel), confirmTitle: action,
                                         destructive: destructive, scope: "gallery", cancel: {}, confirm: {}))
        }
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let differ = CloudSaveQuestion(gameName: name, outcome: .bothChanged, local: .init(hash: "a", saved: now.addingTimeInterval(-20 * 60)),
                                       cloud: .init(hash: "b", saved: now.addingTimeInterval(-26 * 3600), device: "iPhone17,1"), reason: nil,
                                       backups: directory)
        let unreadable = CloudSaveQuestion(gameName: name, outcome: .unreadable, local: .init(hash: "a", saved: now), cloud: nil,
                                           reason: "The Internet connection appears to be offline.", backups: directory)
        switch sheet {
        case .deleteGame, .deleteGameSaves:
            return AnyView(DeleteGameSheet(game: game, shellRoot: "", plan: deletionPlan(game), saves: sheet == .deleteGameSaves))
        case .deleteGameNothing:
            return AnyView(DeleteGameSheet(game: game, shellRoot: "", plan: GameDeletion(titleID: game.titleID, items: [], saves: nil, shellRoot: nil)))
        case .deleteGameMeasuring:
            return AnyView(DeleteGameSheet(game: game, shellRoot: "", measures: false))
        case .removeGame:
            return confirm(t("library.removeQuestion"), subtitle: name, note: t("library.removeNote"), t("library.remove"))
        case .controllersSheet:
            return AnyView(ConsoleControllersSheet(driver: MockConsoleDriver(scenario: .controllers, lang: lang, animated: false), lang: lang, close: {}))
        case .controlsSheet:
            return AnyView(ControlsView(layout: controls))
        case .controlsDiscard:
            return confirm(t("controls.discardTitle"), note: t("controls.discardNote"), cancel: "controls.keepEditing", t("controls.discard"))
        case .cloudFetching, .cloudFetchingLong:
            return AnyView(CloudSaveSheet(gate: cloudGate(.fetching(gameName: name, long: sheet == .cloudFetchingLong), titleID: game.titleID)))
        case .cloudChoose, .cloudChosen:
            return AnyView(CloudSaveSheet(gate: cloudGate(.asking(differ), titleID: game.titleID), picked: sheet == .cloudChosen ? .cloud : nil))
        case .cloudUnreadable:
            return AnyView(CloudSaveSheet(gate: cloudGate(.asking(unreadable), titleID: game.titleID)))
        case .cloudSyncConflict:
            let plan = CloudSaveNow.SyncPlan(
                titleID: game.titleID,
                gameName: name,
                save: directory.appendingPathComponent("save"),
                cloudFile: directory.appendingPathComponent("save.dmsync")
            )
            let prompt = CloudSaveSyncStore.ConflictPrompt(
                plan: plan,
                local: CloudSaveCheck.Save(hash: "a", saved: now.addingTimeInterval(-20 * 60)),
                cloud: CloudSaveCheck.Save(hash: "b", saved: now.addingTimeInterval(-26 * 3600), device: "iPhone17,1")
            )
            return AnyView(CloudSyncConflictSheet(prompt: prompt, picked: .cloud, cancel: {}, choose: { _ in }))
        case .freeSpace:
            return AnyView(FreeSpaceView(m: stores.build, game: game, survey: survey(game), chosen: [.extracted, .oldShaders]))
        case .freeSpaceMeasuring:
            return AnyView(FreeSpaceView(m: stores.build, game: game, survey: nil, measures: false))
        case .freeSpaceConfirm:
            return confirm(String(format: t("free.confirm"), FreeSpaceView.bytes(14_200_000_000)), subtitle: name,
                           note: [t("free.confirmNote"), t("free.cost.extracted"), t("free.cost.oldShaders")].joined(separator: "\n"), t("free.confirmButton"))
        case .buildFilesRemove:
            return AnyView(BuildFilesRemoveSheet(entry: BuildFilesStore.Entry(id: game.id, name: name, folder: "/Volumes/Games/\(game.name)/\(game.titleID)_build",
                                                                              bytes: 18_900_000_000), cancel: {}, confirm: {}))
        case .confirmUninstall:
            return confirm(t("uninstall.title"), note: t("uninstall.confirm"), t("uninstall.confirmButton"))
        case .confirmEngineChannel:
            return confirm(t("engine.switch.title"), note: t("engine.switch.toExperimental"), cancel: "engine.switch.cancel",
                           String(format: t("engine.switch.go"), t("engine.channel.experimental")), destructive: false)
        case .confirmStaleFrameworks:
            return confirm(t("stale.title"), note: String(format: t("stale.message"), "Lantern Coast, Paper Comet"), cancel: "stale.stop", t("stale.go"), destructive: false)
        case .confirmBuildAnyway:
            return confirm(t("fail.confirm.title"), note: t("fail.shaderRegression.risk"), cancel: "fail.confirm.cancel", t("fail.confirm.go"), destructive: false)
        case .confirmRemovePlayer:
            return confirm(String(format: t("players.removeAsk"), "Alex"), note: t("players.removeNote"), cancel: "players.cancel", t("players.remove"))
        case .confirmCancelQueue:
            return confirm(String(format: t("queue.cancelConfirm"), 3), cancel: "queue.keep", t("queue.cancel"))
        case .confirmCancelDraft:
            return confirm(t("flow.cancelTitle"), subtitle: name, note: t("flow.cancelNote"), t("flow.cancel"))
        case .rename, .renameCustom:
            var named = game
            if sheet == .renameCustom { named.customName = "Orchard" }
            return AnyView(RenameGameSheet(game: named))
        case .buildSelected, .buildSelectedEmpty:
            let source = sheet == .buildSelectedEmpty ? GameLibrary(file: directory.appendingPathComponent("empty-\(UUID().uuidString).json"), artwork: artworkFolder) : library
            return AnyView(BuildSelectedSheet(library: source, queue: stores.queue, engineID: stores.engineSync.selection.engineID, close: {}))
        case .supportedGames, .supportedGamesExpanded:
            var supported = catalog.enumerated().map { index, entry in
                SupportedGame(titleID: entry.titleID, name: entry.name, edition: .switch1, version: index % 3 == 0 ? nil : "1.\(index).0",
                              notes: index == 0 ? "Runs at full speed. The first start compiles its shaders, which takes a few minutes." : "")
            }
            if !supported.contains(where: { $0.titleID.uppercased() == GalleryFixtures.mngTitleID.uppercased() }) {
                supported.append(SupportedGame(titleID: GalleryFixtures.mngTitleID, name: "Harbor of Echoes", edition: .switch2, version: nil,
                                               notes: "Supported by MacNativeGames for macOS native builds."))
            }
            return AnyView(SupportedGamesSheet(games: supported, owned: { id in library.games.first { $0.titleID.uppercased() == id.uppercased() } },
                                               covers: .saved(in: library.artworkDirectory, maxPixel: SupportedGamesSheet.coverPixels), showInLibrary: { _ in },
                                               // the first two stand in for profiles improved in this release, the first with an older build
                                               olderBuild: { $0 == library.games.first?.id }, appVersion: "1.5.0",
                                               improved: { id in supported.prefix(2).contains { $0.titleID == id } },
                                               expanded: sheet == .supportedGamesExpanded ? supported.first?.titleID : nil))
        case .batchRefresh, .batchRefreshEmpty:
            var assessments: [UUID: GameRefreshAssessment] = [:]
            if sheet == .batchRefresh {
                for (index, entry) in library.games.prefix(5).enumerated() {
                    assessments[entry.id] = GameRefreshAssessment(heroState: .generalSync(fast: index < 2), hasSpecificUpdate: index == 2, versionLabel: "1.2.0",
                                                                  canFastRefreshMac: index < 2, canFastRefreshIOS: index == 0, needsMissingImgGuideIOS: index == 3,
                                                                  missingOriginalPackage: index == 4, hasUsableSeed: index < 2)
                }
            }
            return AnyView(BatchRefreshSheet(library: library, toolsAge: ToolsAge(assessments: assessments), stores: stores, onConfirmed: {}, close: {}))
        case .imgGuide, .imgGuideNoPackage:
            let assessment = GameRefreshAssessment(heroState: .generalSync(fast: false), hasSpecificUpdate: false, versionLabel: "1.2.0",
                                                   canFastRefreshMac: false, canFastRefreshIOS: false, needsMissingImgGuideIOS: true,
                                                   missingOriginalPackage: sheet == .imgGuideNoPackage)
            return AnyView(MissingImgGuideSheet(context: MissingImgGuideContext(game: game, assessment: assessment), stores: stores, devices: stores.deviceStore,
                                                libraryFolder: library.folder, onResolvedImg: { _ in }, onFallbackFullRebuild: {}, close: {}))
        case .rebuildMode:
            let assessment = GameRefreshAssessment(heroState: .generalSync(fast: false), hasSpecificUpdate: false, versionLabel: "1.2.0",
                                                   canFastRefreshMac: false, canFastRefreshIOS: false, needsMissingImgGuideIOS: true,
                                                   missingOriginalPackage: false, hasUsableSeed: true)
            return AnyView(RebuildModeSheet(game: game, assessment: assessment, stores: stores, libraryFolder: library.folder,
                                            onRebuildWithSeed: { _, _ in }, onChooseImg: { _ in }, onRebuildFromPackage: { _ in }, close: {}))
        case .refreshCompletion:
            let summary = RefreshCompletionSummary(
                isBatch: true,
                items: [
                    RefreshNoticeItem(titleID: "0100CD401DA32000", name: "Balatro", target: BuildTarget.ios, succeeded: true, imgStatus: .unchanged),
                    RefreshNoticeItem(titleID: "0100E65002BB8000", name: "Stardew Valley", target: BuildTarget.ios, succeeded: true, imgStatus: .manualReplace(imgPath: "/Volumes/USB/games/Stardew Valley/Stardew Valley.img", reason: nil)),
                ],
                deviceName: "iPhone"
            )
            return AnyView(RefreshCompletionSheet(summary: summary, revealItem: { _ in }, onViewQueue: {}, close: {}))
        case .saves:   // no device is asked: a devicectl stand-in that answers nothing and the devices the launcher knows (none)
            return AnyView(SavesView(m: stores.build, library: library, gameID: game.id,
                                     saveSettings: stores.saveSettings, players: stores.players,
                                     devicectl: DeviceControl { _ in (false, "") },
                                     support: directory.appendingPathComponent("support", isDirectory: true), listDevices: { [] }))
        case .saveImport:
            let plan = SaveImportPlan.galleryPlaceholder(
                sourceSummary: "/Users/Shared/Exports/Thien_335352527",
                kind: .slotFolder(name: "Thien_335352527"),
                entries: [
                    SaveImportEntry(targetFolder: "save", relativePath: "Thien_335352527/Thien_335352527", byteCount: 1_842_000),
                    SaveImportEntry(targetFolder: "save", relativePath: "Thien_335352527/SaveGameInfo", byteCount: 14_200),
                ],
                hasExistingTargetSave: true,
                recommendedMode: .merge
            )
            return AnyView(SaveImportSheet(gameName: name, plan: plan,
                                           target: "/Volumes/Games/\(game.name)/save/\(game.titleID)", cancel: {}, confirm: { _, _, _ in }))
        case .saveImportMismatch:
            let wrongTID = "0100FD8022DAA000"
            let plan = SaveImportPlan.galleryPlaceholder(
                sourceSummary: "/Users/Shared/Checkpoint/0x\(wrongTID) Super Mario Galaxy 2/20260410-183022 Davy",
                kind: .checkpointFolder(titleID: wrongTID),
                entries: [
                    SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 420_000),
                    SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/Config.bin", byteCount: 8_192),
                ],
                hasExistingTargetSave: true,
                recommendedMode: .replace,
                detectedTitleID: wrongTID,
                titleIDMismatch: SaveTitleIDMismatch(expected: "010099C022B96000", found: wrongTID)
            )
            return AnyView(SaveImportSheet(gameName: name, plan: plan,
                                           target: "/Volumes/Games/\(game.name)/save/010099C022B96000", cancel: {}, confirm: { _, _, _ in }))
        case .saveImportSnapshots:
            let snap1Entries = [
                SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 420_000),
                SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/Config.bin", byteCount: 8_192),
            ]
            let snap2Entries = [
                SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 310_000),
            ]
            let snapshots = [
                SaveImportSnapshot.galleryPlaceholder(
                    id: "20260412-091500 Davy",
                    label: "20260412-091500 Davy",
                    sourceSummary: "/Users/Shared/Checkpoint/0x\(game.titleID) \(name)/20260412-091500 Davy",
                    kind: .checkpointFolder(titleID: game.titleID),
                    entries: snap1Entries,
                    detectedTitleID: game.titleID
                ),
                SaveImportSnapshot.galleryPlaceholder(
                    id: "20260410-183022 Guest",
                    label: "20260410-183022 Guest",
                    sourceSummary: "/Users/Shared/Checkpoint/0x\(game.titleID) \(name)/20260410-183022 Guest",
                    kind: .checkpointFolder(titleID: game.titleID),
                    entries: snap2Entries,
                    detectedTitleID: game.titleID
                ),
            ]
            let plan = SaveImportPlan.galleryPlaceholder(
                sourceSummary: snapshots[0].sourceSummary,
                kind: .checkpointFolder(titleID: game.titleID),
                entries: snap1Entries,
                hasExistingTargetSave: true,
                recommendedMode: .replace,
                detectedTitleID: game.titleID,
                snapshots: snapshots,
                selectedSnapshotID: snapshots[0].id
            )
            return AnyView(SaveImportSheet(gameName: name, plan: plan,
                                           target: "/Volumes/Games/\(game.name)/save/\(game.titleID)", cancel: {}, confirm: { _, _, _ in }))
        case .activityLog, .activityLogEmpty:
            return AnyView(activityLogSheet(empty: sheet == .activityLogEmpty, library: library))
        case .skippedItems:
            let items = [
                SkippedLibraryItem(path: "/Volumes/Games/Update v3.nsp", name: "Update v3.nsp", rootPath: "/Volumes/Games", reason: .orphanSupplement(titleID: "0100000000990800")),
                SkippedLibraryItem(path: "/Volumes/Games/\(game.name).rar", name: "\(game.name).rar", rootPath: "/Volumes/Games", reason: .unextractedArchiveOrSplit),
            ]
            return AnyView(SkippedLibraryItemsOverlay(items: items, openKeysSettings: {}, close: {}, panelOnly: true))
        case .appUpdate:
            stores.appUpdates.update = AppUpdate.Release(tag: "v1.2.0", url: "", digest: nil,
                                                         notes: "## What is new\n\n- Sheets show the game they are about.\n- Return never deletes a game.\n- The Controllers sheet keeps its toasts at the bottom.")
            return AnyView(UpdateSheet(updates: stores.appUpdates, build: stores.build))
        case .playerName, .playerRename:
            let renaming = sheet == .playerRename ? (stores.players.profiles.first ?? stores.players.create(name: "Alex")) : nil
            return AnyView(PlayerNameSheet(players: stores.players, renaming: renaming, close: {}))
        case .buildSteps:
            stores.build.stages = [Stage(id: 1, name: "Extract", state: .done), Stage(id: 2, name: "Romfs", state: .done),
                                   Stage(id: 3, name: "Shaders", state: .running, detail: "31 / 50", percent: 62), Stage(id: 4, name: "Package", state: .pending)]
            return AnyView(BuildProcessStepsSheet(build: stores.build, close: {}))
        case .sendSelectedDevice:
            return AnyView(SendSelectedSheet(mode: .device, build: stores.build, close: {}))
        case .shellCopy:
            let plan = ShellCopyPlan(
                files: 2,
                bytes: 15_000_000_000,
                connection: .wired,
                linkProfile: .usb2(bps: 480_000_000),
                deviceName: "iPhone",
                sizeText: String(format: t("shell.copySize"), "15.0 GB", 2),
                connectionText: String(format: t("shell.copyUSB2"), "480 Mbps", "15.0 GB", 7, 9, "iPhone")
            )
            return AnyView(ShellCopySheet(devices: stores.deviceStore, previewPlan: plan))
        case .cheats:
            return AnyView(CheatsView(m: stores.build, library: library, gameID: game.id, cheatSlipsTokenStore: InMemoryCheatSlipsTokenStore()))
        case .amiibo:
            let sampleCatalog = AmiiboCatalogData(
                entries: [
                    AmiiboEntry(
                        id: "0181010100b40502",
                        name: "Isabelle - Winter",
                        amiiboSeries: "Animal Crossing",
                        gameSeries: "Animal Crossing",
                        type: "Card",
                        usagesByTitleID: [game.titleID.uppercased(): ["Invite to campsite or Photopia"]]
                    ),
                    AmiiboEntry(
                        id: "0100000000040002",
                        name: "Link",
                        amiiboSeries: "Super Smash Bros.",
                        gameSeries: "The Legend of Zelda",
                        type: "Figure",
                        usagesByTitleID: [game.titleID.uppercased(): ["Receive bonus daily items"]]
                    ),
                ],
                fetchedAt: Date()
            )
            let sampleLocal = [
                AmiiboFiles.LocalAmiibo(
                    url: URL(fileURLWithPath: "/tmp/Isabelle_Winter_00b405.bin"),
                    fileName: "Isabelle_Winter_00b405.bin",
                    idHex: "0181010100b40502",
                    byteCount: 540
                )
            ]
            return AnyView(AmiiboView(
                m: stores.build,
                library: library,
                gameID: game.id,
                previewCatalog: sampleCatalog,
                previewLocal: sampleLocal
            ))
        case .cheatsFetchPreview:
            let localSample = """
            [Infinite HP]
            04000000 00180020 000003E7
            [Custom Speed]
            04000000 00180080 3F800000
            """
            let onlineSample = """
            {Master Code}
            04000000 00000010 00000001

            [Infinite HP]
            04000000 00180020 000003E7

            [Moon Jump]
            80000202
            04000000 00000400 D503201F
            20000000

            [Max Rupees]
            04100000 00004200 000F423F
            """
            let diff = CheatFetcher.diffSummary(localText: localSample, onlineText: onlineSample, rxEnd: 0x100000, buildID: "CD57B23FA4BBAD65")
            let preview = CheatOnlinePreview(
                titleID: game.titleID,
                buildID: "CD57B23FA4BBAD65",
                localText: localSample,
                onlineText: onlineSample,
                sources: ["switch-cheats-db", "cheats_gbatemp"],
                entryCount: diff.onlineCount,
                diff: diff
            )
            let expanded = Set(diff.entries.first.map { [$0.id] } ?? [])
            return AnyView(
                CheatsFetchPreviewSheet(
                    preview: preview,
                    initialExpandedIDs: expanded,
                    onKeepLocal: {},
                    onMergeAdded: {},
                    onReplaceWithOnline: {}
                )
            )
        case .cheatSlipsToken:
            return AnyView(CheatSlipsTokenSheet(tokenStore: InMemoryCheatSlipsTokenStore()))
        case .invalidXcode:   // Settings › Tools, Choose… with an app that is not Xcode (ToolsCard)
            return AnyView(DSSheet(title: t("xcodeChoice.invalid")) { EmptyView() } buttons: { DSSheetPrimaryButton(t("library.ok")) {} })
        case .confirmModBuild:
            return AnyView(ModBuildPrompt(name: "oot-hr", script: "mals_po.py", needs: ["Pack/ZsDic.pack.zs", "Mals"],
                                          cancel: {}, confirm: {}))
        case .confirmTestedValues:
            return confirm(t("launch.useTested"), subtitle: name, note: String(format: t("launch.useTestedMany"), 3), t("launch.useTested"), destructive: false)
        case .seedCompressionPrompt, .seedCompressionProgress, .seedCompressionDone, .seedCompressionDonePartial, .seedCompressionDoneStopped:
            return AnyView(seedCompressionGallerySheet(sheet, stores: stores, library: library))
        case .mngSaveMigration:
            let mngSource = directory.appendingPathComponent("MacNativeGames/TOTK/profile/save/53574e415449564578626c0000000001")
            let nxTarget = directory.appendingPathComponent("Saves/0100F2C0115B6000")
            let coordinator = MngSaveMigrationCoordinator(defaults: stores.defaults)
            let now = Date(timeIntervalSince1970: 1_790_000_000)
            coordinator.prompt = MngMigrationQuestion(
                titleID: GalleryFixtures.mngTitleID,
                gameName: name,
                appPath: directory.appendingPathComponent("\(game.name).app").path,
                assessment: .bothHaveSaves(
                    mngSource: mngSource,
                    nxTarget: nxTarget,
                    nxExisting: nxTarget,
                    mngFiles: 12,
                    mngNewest: now.addingTimeInterval(-3600),
                    nxFiles: 8,
                    nxNewest: now.addingTimeInterval(-120)
                )
            )
            return AnyView(MngSaveMigrationSheet(coordinator: coordinator, saveSettings: stores.saveSettings))
        case .queueEdit:
            let entry = QueueEntry(game: game, engineID: stores.engineSync.selection.engineID, target: BuildTarget.mac)
            stores.queue.enqueue([entry])
            guard let qGame = stores.queue.games.first else { return AnyView(EmptyView()) }
            return AnyView(QueueEntryEditSheet(game: qGame, queue: stores.queue, build: stores.build, close: {}))
        }
    }
}

extension GalleryFixtures {
    /// The Activity Log on a play history of the fixture's first three games and one removed game, over the two weeks before a
    /// fixed day, the first game opened.
    fileprivate func activityLogSheet(empty: Bool, library: GameLibrary) -> some View {
        let store = PlaySessionStore(file: nil)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let calendar = Calendar(identifier: .gregorian)
        func play(_ id: String, _ title: String, _ days: [(Int, Double)]) {
            for (ago, minutes) in days {
                let start = calendar.date(byAdding: .day, value: -ago, to: now) ?? now
                store.started(titleID: id, title: title, at: start, calendar: calendar)
                store.ended(titleID: id, at: start.addingTimeInterval(minutes * 60))
            }
        }
        let games = Array(library.games.prefix(3))
        if !empty {
            let plans: [[(Int, Double)]] = [
                [(13, 65), (12, 80), (10, 95), (9, 50), (7, 110), (6, 75), (4, 120), (3, 60), (1, 105), (0, 100)],
                [(11, 55), (8, 70), (5, 85), (2, 65), (1, 45)],
                [(9, 40), (4, 35), (0, 50)],
            ]
            for (game, plan) in zip(games, plans) { play(game.titleID, game.displayName(lang), plan) }
            play("0100AA0000090000", "Solaris Prime", [(13, 45), (6, 50), (40, 30)])
        }
        let folder = artworkFolder
        return ActivityLogSheet(store: store, owned: { id in library.games.first { $0.titleID.uppercased() == id } },
                                cover: { GameLibrary.artwork(for: $0, slot: .thumbnail, repo: "", banners: folder, maxPixel: ArtworkImages.cardPixels) },
                                showInLibrary: { _ in }, now: now, initialExpandedID: games.first?.titleID.uppercased())
    }

    fileprivate func seedCompressionGallerySheet(_ sheet: GallerySheet, stores: LauncherStores, library: GameLibrary) -> some View {
        let sampleGames = Array(library.games.prefix(6))
        let scanGames: [SeedScanGame] = sampleGames.enumerated().map { idx, g in
            let before = Int64((6 - idx) * 240_000_000)
            return SeedScanGame(
                titleID: g.titleID,
                appName: g.name,
                files: ["b-108c5f92c3c4.img"],
                uncompressedBytes: before,
                estimatedCompressedBytes: Int64(Double(before) * 0.08)
            )
        }
        let totalBefore = scanGames.reduce(Int64(0)) { $0 + $1.uncompressedBytes }
        let totalEstAfter = scanGames.reduce(Int64(0)) { $0 + $1.estimatedCompressedBytes }
        switch sheet {
        case .seedCompressionPrompt:
            let scan = SeedScanResult(
                seedRoot: "/Users/Shared/nxnative/build-seeds",
                zstdAvailable: true,
                totalGames: scanGames.count,
                totalFiles: scanGames.count,
                uncompressedBytes: totalBefore,
                estimatedCompressedBytes: totalEstAfter,
                estimatedSavedBytes: max(0, totalBefore - totalEstAfter),
                games: scanGames
            )
            stores.seedCompression.setGalleryState(phase: .prompt(scan))
        case .seedCompressionProgress:
            let items: [SeedCompressionStore.ItemProgress] = scanGames.enumerated().map { idx, g in
                let after = Int64(Double(g.uncompressedBytes) * 0.08)
                switch idx {
                case 0:
                    return .init(titleID: g.titleID, appName: g.appName, beforeBytes: g.uncompressedBytes,
                                 afterBytes: after, savedBytes: g.uncompressedBytes - after, filesCompressed: 1, status: .done)
                case 1:
                    return .init(titleID: g.titleID, appName: g.appName, beforeBytes: g.uncompressedBytes, status: .compressing)
                case 2:
                    return .init(titleID: g.titleID, appName: g.appName, beforeBytes: g.uncompressedBytes, status: .failed, error: "Insufficient disk space")
                default:
                    return .init(titleID: g.titleID, appName: g.appName, beforeBytes: g.uncompressedBytes, status: .waiting)
                }
            }
            let done0 = items[0]
            let running = SeedCompressionStore.RunningState(
                totalGames: items.count,
                totalBytes: totalBefore,
                processedBytes: done0.beforeBytes + items[2].beforeBytes,
                freedBytes: done0.savedBytes,
                currentIndex: 2,
                currentTitleID: items[1].titleID,
                currentName: items[1].appName,
                items: items,
                stopping: false
            )
            stores.seedCompression.setGalleryState(phase: .running(running))
        case .seedCompressionDone, .seedCompressionDonePartial, .seedCompressionDoneStopped:
            let status: SeedCompressSummary.Status = sheet == .seedCompressionDone ? .completed
                : (sheet == .seedCompressionDonePartial ? .partial : .stopped)
            let count = sheet == .seedCompressionDoneStopped ? 2 : 4
            let results: [SeedCompressItemResult] = scanGames.prefix(count).enumerated().map { idx, g in
                if sheet == .seedCompressionDonePartial && idx == 2 {
                    return SeedCompressItemResult(
                        titleID: g.titleID,
                        status: "error",
                        beforeBytes: g.uncompressedBytes,
                        afterBytes: g.uncompressedBytes,
                        savedBytes: 0,
                        filesCompressed: 0,
                        error: "Verification mismatch"
                    )
                }
                let after = Int64(Double(g.uncompressedBytes) * 0.08)
                return SeedCompressItemResult(
                    titleID: g.titleID,
                    status: "completed",
                    beforeBytes: g.uncompressedBytes,
                    afterBytes: after,
                    savedBytes: g.uncompressedBytes - after,
                    filesCompressed: 1
                )
            }
            let sumBefore = results.reduce(Int64(0)) { $0 + $1.beforeBytes }
            let sumAfter = results.reduce(Int64(0)) { $0 + $1.afterBytes }
            let completedCount = results.filter { $0.status == "completed" }.count
            let failedCount = results.filter { $0.status == "error" }.count
            let summary = SeedCompressSummary(
                status: status,
                completedGames: completedCount,
                failedGames: failedCount,
                beforeBytes: sumBefore,
                afterBytes: sumAfter,
                savedBytes: max(0, sumBefore - sumAfter),
                elapsedSec: 12.4,
                results: results
            )
            stores.seedCompression.setGalleryState(phase: .done(summary))
        default:
            break
        }
        let activeLang = self.lang
        return SeedCompressionSheet(store: stores.seedCompression) { tid in
            library.games.first { $0.titleID.uppercased() == tid }?.displayName(activeLang)
        }
    }
}
