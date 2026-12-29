import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Multi-engine build switching, per-engine launch menu, and Manage items for `LauncherView`.
extension LauncherView {
    /// Launches the requested engine's Mac `.app` without changing the game's persisted default build.
    func launchWithMacEngine(_ game: LibraryGame, upstream: EngineUpstreamKind) {
        guard !launching, let targeted = game.targetingMacBuild(upstream) else { return }
        primaryAction(targeted)
    }

    /// Persists the preferred default Mac engine build for `game`.
    func setDefaultMacEngine(_ game: LibraryGame, upstream: EngineUpstreamKind) {
        library.setPreferredMacUpstream(upstream, for: game.id)
    }

    /// Compact glass dropdown placed beside Play on the hero when a game has 2+ Mac engine builds.
    @ViewBuilder func heroEngineMenu(_ game: LibraryGame) -> some View {
        let builds = game.sortedMacBuilds
        if game.isReady, builds.count > 1 {
            let active = game.activeMacUpstream(defaults: library.defaults) ?? builds.first?.upstream ?? .nxnative
            let enabled = !launching && artworkEditor == nil
            let launchOptions = builds.map { build in
                (value: "launch." + build.upstream.rawValue,
                 label: String(format: loc.t("library.launchWithEngine"), build.upstream.displayName))
            }
            let defaultOptions = builds.map { build in
                (value: "default." + build.upstream.rawValue,
                 label: String(format: loc.t("library.setDefaultEngine"), build.upstream.displayName))
            }
            let symbols = Dictionary(uniqueKeysWithValues: builds.map { ("launch." + $0.upstream.rawValue, "play.fill") })
            let dividers: Set<String> = defaultOptions.first.map { [$0.value] } ?? []
            LauncherDropdown(
                options: launchOptions + defaultOptions,
                selection: "default." + active.rawValue,
                label: loc.t("library.switchBuild.menu"),
                symbols: symbols,
                dividersBefore: dividers,
                choose: { choice in
                    if choice.hasPrefix("launch."),
                       let upstream = EngineUpstreamKind(rawValue: String(choice.dropFirst("launch.".count))) {
                        launchWithMacEngine(game, upstream: upstream)
                    } else if choice.hasPrefix("default."),
                              let upstream = EngineUpstreamKind(rawValue: String(choice.dropFirst("default.".count))) {
                        setDefaultMacEngine(game, upstream: upstream)
                    }
                }
            ) { open in
                heroEngineMenuLabel(title: active.displayName, symbol: "square.stack.3d.up.fill", open: open)
                    .launcherHover(enabled: enabled)
            }
            .disabled(!enabled)
            .help(loc.t("library.switchBuild.menu"))
            .accessibilityIdentifier("hero.engineMenu")
            .padTarget("hero.engine", scope: "main", enabled: enabled) {
                if let index = builds.firstIndex(where: { $0.upstream == active }) {
                    setDefaultMacEngine(game, upstream: builds[(index + 1) % builds.count].upstream)
                }
            }
        }
    }

    /// The Manage menu's rows for a game, wired to the launcher's sheets and multi-engine actions.
    func manageItems(_ game: LibraryGame) -> [ManageItem] {
        let builtUpstreams = game.sortedMacBuilds.map(\.upstream)
        let activeUpstream = game.activeMacUpstream(defaults: library.defaults)
        return ManageItem.list(
            game: game,
            labels: loc.t,
            running: m.running,
            olderTools: toolsAge.older.contains(game.id),
            activeBuildID: activeBuildID,
            hasBuildFolder: !BuildFolder.locations(for: game).isEmpty,
            buildFilesTitle: BuildFiles.menuTitle(stores.buildFiles, game: game.id, t: loc.t),
            hasLog: GameLog.latest(titleID: game.titleID, appPath: game.appPath) != nil,
            deviceName: devices.deviceName(game.installedDevice),
            launching: launching,
            activeUpstream: activeUpstream,
            builtUpstreams: builtUpstreams,
            canRebuildFromSeed: canRebuildGameFromSeedOrImg(game),
            actions: ManageActions(
                rebuild: { triggerLibraryRebuild(game) },
                openOnDevice: { openOnDevice(game) },
                launchWithEngine: { upstream in launchWithMacEngine(game, upstream: upstream) },
                setDefaultEngine: { upstream in setDefaultMacEngine(game, upstream: upstream) },
                options: { optionsFor = game.id },
                saves: { savesFor = game.id },
                cheats: { cheatsFor = game.id },
                amiibo: { amiiboFor = game.id },
                changeArtwork: { page = .library; openArtwork(game) },
                rename: { renaming = game },
                reveal: { if let path = game.revealTarget { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } },
                showLog: { if let log = GameLog.latest(titleID: game.titleID, appPath: game.appPath) { GameLog.show(log) } },
                removeBuildFiles: { stores.buildFiles.askForGame(game.id, building: m.running && activeBuildID == game.id) },
                remove: { removing = game },
                delete: { deleting = game }
            )
        )
    }

    func manageItems(for game: LibraryGame?) -> [ManageItem] { game.map(manageItems) ?? [] }
}
