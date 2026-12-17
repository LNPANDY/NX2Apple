import XCTest
import SwiftUI
import NXModel
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher

/// The live console driver over a real GameLibrary in a temporary folder, with fake controllers and a fake launch call.
@MainActor final class ConsoleLiveTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private let titleID = "01001A9012345000"
    private let bundleID = "org.nxnative.consolelivetests"

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ConsoleLiveTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: temporary)
        for key in ["launcher.DM_FPS_TARGET"] { CFPreferencesSetAppValue(key as CFString, nil, bundleID as CFString) }
        CFPreferencesAppSynchronize(bundleID as CFString)
    }

    private func makeApp(name: String = "Hades") throws -> URL {
        let app = temporary.appendingPathComponent(name + ".app")
        let macos = app.appendingPathComponent("Contents/MacOS"), dm = app.appendingPathComponent("Contents/Resources/dm")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dm, withIntermediateDirectories: true)
        for exe in ["nxnative", "dmhost"] { try FileManager.default.createSymbolicLink(at: macos.appendingPathComponent(exe), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true")) }
        let info: [String: Any] = ["DMTitleID": titleID, "CFBundleDisplayName": name, "CFBundleExecutable": "nxnative", "CFBundleIdentifier": bundleID,
                                   "CFBundleShortVersionString": "1.2.3"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let list = #"{"schema":1,"settings":[{"env":"DM_FPS_TARGET","kind":"choice","label":"Frame rate","note":"","default":"60","section":"Game","options":[["30","30 fps"],["60","60 fps"]]}]}"#
        try Data(list.utf8).write(to: dm.appendingPathComponent("launcher.json"))
        return app
    }

    private struct Launch { var game: LibraryGame; var environment: [String: String] }

    private func makeDriver(grace: TimeInterval = 0, controls: ControlLayout? = nil, pads: [ConsolePadSnapshot] = [], launched: @escaping (Launch) -> Void = { _ in }) throws
        -> (LiveConsoleDriver, GameLibrary, ControlLayout) {
        let library = GameLibrary(file: temporary.appendingPathComponent("library.json"))
        _ = try library.addApp(try makeApp())
        let layout = controls ?? ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests"))
        let driver = LiveConsoleDriver(launchGracePeriod: grace, library: library, controls: layout, repo: { "" }, lang: { .en }, labels: { L10n.string($0, .en) },
                                       pads: { pads }, launch: { game, env, done in launched(Launch(game: game, environment: env)); done(4242, nil) },
                                       artwork: { _, _ in nil }, startingTimeout: 0.2, observeSystem: false)
        return (driver, library, layout)
    }

    func testLibraryEntriesBecomeConsoleGames() throws {
        let (driver, library, _) = try makeDriver()
        let game = try XCTUnwrap(driver.state.games.first)
        XCTAssertEqual(library.games.count, 1)
        XCTAssertEqual(game.title, "Hades")
        XCTAssertEqual(game.version, "1.2.3")
        XCTAssertEqual(game.status, .ready)
        XCTAssertEqual(game.platforms, [.mac])
        XCTAssertTrue(game.settings.map(\.env).contains("DM_FPS_TARGET"))
        XCTAssertEqual(game.values["DM_FPS_TARGET"], "60")
        XCTAssertEqual(driver.state.focusedGameID, game.id)
    }

    func testStatusAndPlatformsPerLibraryEntry() {
        let broken = LibraryGame(titleID: titleID, name: "A", appPath: "/gone/A.app")
        XCTAssertEqual(LiveConsoleDriver.status(of: broken, brokenMessage: "x"), .broken("x"))
        XCTAssertEqual(LiveConsoleDriver.status(of: LibraryGame(titleID: titleID, name: "B"), brokenMessage: "x"), .needsData)
        var chosen = LibraryGame(titleID: titleID, name: "C")
        chosen.inputs = ["keys": ["/k"]]
        XCTAssertEqual(LiveConsoleDriver.status(of: chosen, brokenMessage: "x"), .needsBuild)
        XCTAssertEqual(LiveConsoleDriver.platforms(of: broken), [.mac])
    }

    func testUnbuiltGameCanQueueAndStartWithSavedKeys() throws {
        let (driver, library, _) = try makeDriver()
        let stores = LauncherStores(localizer: Localizer(.en), defaults: testDefaults)
        let package = temporary.appendingPathComponent("base.nsp")
        try Data("package".utf8).write(to: package)
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data("keys".utf8).write(to: keys)
        var game = LibraryGame(titleID: "01001A9012346000", name: "Unbuilt")
        game.inputs = ["base": [package.path]]
        game.outputDirectory = temporary.path
        library.upsert(game)
        driver.refresh()
        let queue = BuildQueueStore(file: nil, engineID: { "test-engine" }, busy: { false }, start: { _ in nil })
        driver.bindBuilds(stores.build, queue: queue)
        driver.buildEngineID = { "test-engine" }
        driver.openOptions(game.id.uuidString)
        let optionGame = try XCTUnwrap(driver.state.games.first { $0.id == game.id.uuidString })
        XCTAssertEqual(driver.state.presentedSheet, .options(game.id.uuidString))
        XCTAssertEqual(ConsoleGameOptionsList<LiveConsoleDriver>.firstTarget(optionGame), "console.options.build")

        driver.buildGame(game.id.uuidString, queueOnly: true)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertEqual(driver.state.toast?.message, L10n.string("console.build.missingKeys", .en))

        stores.build.saveKeys(keys.path)
        driver.buildGame(game.id.uuidString, queueOnly: true)
        XCTAssertEqual(queue.queued.count, 1)
        XCTAssertEqual(queue.queued.first?.inputs["base"], [package.path])
        XCTAssertEqual(queue.queued.first?.outputDirectory, temporary.path)
        XCTAssertEqual(queue.queued.first?.engineID, "test-engine")
        XCTAssertEqual(queue.queued.first?.target, BuildTarget.mac)
        XCTAssertEqual(driver.state.presentedSheet, .builds)

        driver.back()
        driver.buildGame(game.id.uuidString, queueOnly: false)
        XCTAssertEqual(queue.running?.gameID, game.id)
        XCTAssertEqual(queue.entries.count, 1)
        XCTAssertEqual(LiveConsoleDriver.builds(running: true, stopping: false, title: "Unbuilt", stages: [], queue: queue.entries).queue.first?.name, "Unbuilt")
    }

    func testUnbuiltGameReportsMissingPackageBeforeQueueing() throws {
        let (driver, library, _) = try makeDriver()
        let stores = LauncherStores(localizer: Localizer(.en), defaults: testDefaults)
        var game = LibraryGame(titleID: "01001A9012346000", name: "Unbuilt")
        game.inputs = ["base": [temporary.appendingPathComponent("gone.nsp").path]]
        library.upsert(game)
        driver.refresh()
        let queue = BuildQueueStore(file: nil, engineID: { "test-engine" }, busy: { false }, start: { _ in nil })
        driver.bindBuilds(stores.build, queue: queue)
        driver.buildGame(game.id.uuidString, queueOnly: false)
        XCTAssertTrue(queue.entries.isEmpty)
        XCTAssertTrue(driver.state.toast?.message.contains("gone.nsp") == true)
    }

    func testPlayRoutesToTheLaunchWithTheDesktopEnvironment() throws {
        var launches: [Launch] = []
        let (driver, _, layout) = try makeDriver { launches.append($0) }
        layout.padMerge = true
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(launches.first?.environment["DM_PAD_MERGE"], "1")
        XCTAssertEqual(launches.first?.environment["DM_LAUNCHER"], "0")
        if let main = NSScreen.main { XCTAssertEqual(launches.first?.environment["DM_SCREEN"], GameStart.displayID(of: main).map(String.init), "the game opens on the launcher's display") }
        XCTAssertEqual(launches.first?.environment["DM_FULLSCREEN"], "1", "console mode plays fullscreen whatever Display says")
        XCTAssertEqual(launches.first?.game.titleID, titleID)
        let expected = launches.first.map { GameStart.environment(for: $0.game, library: GameLibrary(file: temporary.appendingPathComponent("other.json")), controls: layout, repo: "", labels: { L10n.string($0, .en) }, lang: .en, fullscreen: true, homeMenu: true) }
        XCTAssertEqual(launches.first?.environment, expected, "the same function the desktop Play uses, with the console's fullscreen and Home menu")
    }

    func testBackDuringLaunchGracePreventsLaunchAndRetryLaunchesOnce() async throws {
        var launches: [Launch] = []
        let (driver, _, _) = try makeDriver(grace: 0.08) { launches.append($0) }
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        XCTAssertTrue(driver.state.launchCancellable)
        XCTAssertTrue(launches.isEmpty)
        driver.back()
        XCTAssertNil(driver.state.startingGameID)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(launches.isEmpty)
        driver.play(id); driver.play(id)
        for _ in 0..<50 where driver.state.starting != .opening { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(launches.count, 1)
        XCTAssertFalse(driver.state.launchCancellable)
        driver.back()
        XCTAssertNil(driver.state.startingGameID)
        XCTAssertEqual(driver.tracking.gameID, id, "The real process stays tracked after dismissing loading")
    }

    func testCancelledPreparationCannotLaunchAfterRetryingSameGame() throws {
        var launches: [Launch] = []
        let (driver, _, _) = try makeDriver { launches.append($0) }
        var releases: [() -> Void] = []
        var ended = 0
        driver.prepareLaunch = { releases.append($0) }
        driver.gameEnded = { ended += 1 }
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        driver.back()
        XCTAssertNil(driver.state.startingGameID)
        driver.play(id)
        XCTAssertEqual(releases.count, 2)
        releases[0]()
        XCTAssertTrue(launches.isEmpty)
        XCTAssertEqual(ended, 1)
        releases[1]()
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(driver.state.startingGameID, id)
    }

    func testAGameStartsWithThePointerHiddenWhenTheConsoleHadItHidden() throws {
        var launches: [Launch] = []
        let (driver, _, _) = try makeDriver { launches.append($0) }
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.pointerHidden = { true }
        driver.play(id)
        XCTAssertEqual(launches.last?.environment["DM_CURSOR_HIDDEN"], "1", "the new process would show the pointer until its own idle wait ends")
        driver.state.returnFromGame()
        driver.pointerHidden = { false }
        driver.play(id)
        XCTAssertEqual(launches.count, 2)
        XCTAssertNil(launches.last?.environment["DM_CURSOR_HIDDEN"], "a visible pointer stays the game's default")
    }

    func testAGameStartedWithThePointerHiddenGetsTheFrontYielded() throws {
        let app = try makeApp().path
        XCTAssertEqual(LiveConsoleDriver.yieldTarget(environment: ["DM_CURSOR_HIDDEN": "1"], appPath: app), bundleID,
                       "LaunchServices activating the game shows the pointer for a moment")
        XCTAssertNil(LiveConsoleDriver.yieldTarget(environment: [:], appPath: app), "with the pointer visible LaunchServices activates the game as before")
        XCTAssertNil(LiveConsoleDriver.yieldTarget(environment: ["DM_CURSOR_HIDDEN": "1"], appPath: temporary.appendingPathComponent("Missing.app").path))
    }

    func testConsoleLaunchesFullscreenOverTheSavedDisplayChoice() throws {
        var launches: [Launch] = []
        let (driver, library, _) = try makeDriver { launches.append($0) }
        let game = try XCTUnwrap(library.games.first)
        let display = try XCTUnwrap(LaunchSetting.forMac(app: game.appPath, titleID: game.titleID, repo: "", labels: { $0 })?.first { $0.env == "DM_FULLSCREEN" })
        library.setLaunchOption(display, display.onValue, for: game.id)   // a saved Fullscreen choice, as the desktop would record it
        driver.refresh()
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        XCTAssertEqual(launches.first?.environment["DM_FULLSCREEN"], "1")
        XCTAssertNil(driver.state.games.first?.visibleSettings.first { $0.env == "DM_FULLSCREEN" }, "the sheet does not offer what Play overrides")
    }

    func testStartingEndsWhenTheGameQuits() async throws {
        let (driver, _, _) = try makeDriver()
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        for _ in 0..<50 where driver.state.starting != .opening { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(driver.state.startingGameID, id)
        XCTAssertEqual(driver.state.starting, .opening)
        driver.gameDidTerminate(pid: 1)
        XCTAssertEqual(driver.state.startingGameID, id, "another process changes nothing")
        driver.gameDidTerminate(pid: 4242)
        XCTAssertNil(driver.state.startingGameID)
        XCTAssertFalse(driver.state.exited)
        XCTAssertEqual(driver.state.focusedGameID, id, "the selected game is kept")
    }

    /// #336: a game that found the system keeping the Home button for itself gets the hint once, after it quit, in console mode.
    func testHomeButtonHintShowsOnceWhenTheSystemKeepsHome() async throws {
        let (driver, _, _) = try makeDriver()
        let defaults = TestDefaults.make("ConsoleLiveTests-home")
        var reported: String? = "system", opened = 0
        driver.homeButtonReported = { _ in reported }
        driver.homeHintDefaults = defaults
        driver.isMacOS27 = true
        driver.openHomeSettings = { opened += 1 }
        let id = try XCTUnwrap(driver.state.games.first?.id)
        func playAndQuit() async throws {
            driver.play(id)
            for _ in 0..<50 where driver.state.starting != .opening { try await Task.sleep(nanoseconds: 20_000_000) }
            driver.gameDidTerminate(pid: 4242)
        }
        try await playAndQuit()
        XCTAssertEqual(driver.state.presentedSheet, .homeButtonHint)
        XCTAssertTrue(defaults.bool(forKey: HomeButtonHint.shownKey))
        driver.openHomeButtonSettings()
        XCTAssertEqual(opened, 1, "the button opens the setting")
        XCTAssertNil(driver.state.presentedSheet, "and closes the hint")
        try await playAndQuit()
        XCTAssertNil(driver.state.presentedSheet, "once only")

        defaults.removeObject(forKey: HomeButtonHint.shownKey)
        reported = "app"
        try await playAndQuit()
        XCTAssertNil(driver.state.presentedSheet, "the app decides: no hint")
        reported = nil
        try await playAndQuit()
        XCTAssertNil(driver.state.presentedSheet, "an older game or macOS 26 wrote nothing: no hint")
        reported = "system"; driver.isMacOS27 = false
        try await playAndQuit()
        XCTAssertNil(driver.state.presentedSheet, "before macOS 27 the Home button does not quit, so there is nothing to explain")
    }

    /// #336: the game's quit prompt gets its texts in the launcher's language, with the game's name. #952: a game started from console
    /// mode also gets the Home menu's three (Resume, Back to console mode, its title) and the way back to the launcher.
    func testPlayPassesTheHomeQuitTexts() throws {
        var launches: [Launch] = []
        let (driver, library, layout) = try makeDriver { launches.append($0) }
        driver.play(try XCTUnwrap(driver.state.games.first?.id))
        let environment = try XCTUnwrap(launches.first?.environment)
        let text = try XCTUnwrap(environment["DM_HOME_QUIT_TEXT"])
        XCTAssertEqual(text.components(separatedBy: "\n"), ["Keep holding to quit", "Quit Hades?", "Unsaved progress will be lost.", "Quit", "Cancel",
                                                             "Resume", "Back to console mode", "Hades"])
        XCTAssertEqual(environment["DM_HOME_MENU_LAUNCHER"], "1", "Back to console mode is offered")
        XCTAssertEqual(environment["DM_LAUNCHER_BUNDLE_ID"], Bundle.main.bundleIdentifier, "the game hands the front back to this app")
        // the desktop's Play stays as it was: no Home menu row, five texts
        let game = try XCTUnwrap(library.games.first)
        let desktop = GameStart.environment(for: game, library: library, controls: layout, repo: "", labels: { L10n.string($0, .en) }, lang: .en)
        XCTAssertNil(desktop["DM_HOME_MENU_LAUNCHER"])
        XCTAssertNil(desktop["DM_LAUNCHER_BUNDLE_ID"])
        XCTAssertEqual(desktop["DM_HOME_QUIT_TEXT"]?.components(separatedBy: "\n").count, 5)
    }

    func testOptionsRoundTripThroughSavedChoices() throws {
        let (driver, library, _) = try makeDriver()
        let game = try XCTUnwrap(library.games.first)
        let id = game.id.uuidString
        driver.setOption(gameID: id, setting: "DM_FPS_TARGET", value: "30")
        XCTAssertEqual(driver.state.games.first?.values["DM_FPS_TARGET"], "30")
        let setting = try XCTUnwrap(driver.state.games.first?.settings.first { $0.env == "DM_FPS_TARGET" })
        XCTAssertEqual(SavedChoices(app: game.appPath, titleID: game.titleID).current(setting), "30", "the same store LaunchOptionsView reads")
        driver.refresh()
        XCTAssertEqual(driver.state.games.first?.values["DM_FPS_TARGET"], "30")
        driver.setOption(gameID: id, setting: "DM_FPS_TARGET", value: "60")
        XCTAssertNil(SavedChoices(app: game.appPath, titleID: game.titleID).value(setting), "the default removes the saved choice")
        driver.setOption(gameID: id, setting: "DM_FPS_TARGET", value: "999")
        XCTAssertEqual(driver.state.games.first?.values["DM_FPS_TARGET"], "60", "a value the build does not offer is refused")
    }

    func testControllerSnapshotMapping() {
        let xbox = ConsolePadSnapshot(id: "a", name: "Wireless Controller", category: "Xbox One", playerIndex: 2, battery: 0.76, charging: false).controller
        XCTAssertEqual(xbox.kind, .xbox)
        XCTAssertEqual(xbox.player, 2)
        XCTAssertEqual(xbox.batteryPercent, 76)
        XCTAssertEqual(ConsolePadSnapshot(id: "b", name: "p", category: "Switch Pro Controller", playerIndex: nil).controller.kind, .fullSize)
        XCTAssertEqual(ConsolePadSnapshot(id: "c", name: "j", category: "Nintendo Switch JoyCon (L/R)", playerIndex: 1).controller.kind, .paired)
        XCTAssertEqual(ConsolePadSnapshot(id: "l", name: "Joy-Con (L)", category: "Joy-Con (L)", playerIndex: 3).controller.kind, .gamepad,
                       "a lone half is not the paired kind and not Xbox")
        let ps = ConsolePadSnapshot(id: "d", name: "DualSense", category: "DualSense", playerIndex: 4, battery: 0.1, charging: true).controller
        XCTAssertEqual(ps.kind, .gamepad)
        XCTAssertTrue(ps.charging)
        XCTAssertNil(ConsolePadSnapshot(id: "e", name: "x", category: nil, playerIndex: nil).controller.battery)
    }

    func testDriverShowsFakeControllersAndTheSharedPlayerMode() throws {
        let pads = [ConsolePadSnapshot(id: "a", name: "Pad", category: "Xbox One", playerIndex: 1, battery: 0.5)]
        let (driver, _, layout) = try makeDriver(pads: pads)
        XCTAssertEqual(driver.state.controllers.map(\.id), ["a"])
        driver.setPadMerge(true)
        XCTAssertTrue(layout.padMerge)
        XCTAssertTrue(driver.state.padMerge)
        driver.disconnect(controllerID: "a")
        XCTAssertNotNil(driver.state.toast, "a Bluetooth controller cannot be dropped by an app: the toast says where")
    }

    /// A game's options page keeps what it read when it opened (its cloud save, whether Reset applies) across a rebuilt list, and
    /// Reset shows as soon as an option differs.
    func testOpenOptionsKeepTheirDetails() throws {
        let (driver, _, _) = try makeDriver()
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.openOptions(id)
        XCTAssertNotNil(driver.state.games.first?.save, "the cloud save's state is read with the options")
        XCTAssertNotNil(driver.state.games.first?.cheats)
        driver.setOption(gameID: id, setting: "DM_FPS_TARGET", value: "30")
        XCTAssertEqual(driver.state.games.first?.canReset, true, "an option that differs shows Reset at once")
        driver.refresh()
        XCTAssertNotNil(driver.state.games.first?.save, "a rebuilt list keeps the open page's details")
        XCTAssertEqual(driver.state.games.first?.canReset, true)
        driver.setOption(gameID: id, setting: "DM_FPS_TARGET", value: "60")
    }

    /// The console's button mapping is the Controls page's controller layout: a button changed there makes it Custom, Reset goes back
    /// to the standard layout, and the sheet shows what the layout sends.
    func testMappingChangesTheSharedControllerLayout() throws {
        let (driver, _, layout) = try makeDriver(pads: [])
        driver.openMenu()
        XCTAssertEqual(driver.state.presentedSheet, .menu)
        driver.openMapping()
        XCTAssertEqual(driver.state.presentedSheet, .mapping)
        driver.openMappingRow("A")
        XCTAssertEqual(driver.state.mappingRow, "A")
        driver.setPadSends(button: "A", to: "B")
        driver.refreshPadLayout()
        XCTAssertEqual(layout.padMode, .custom)
        XCTAssertEqual(layout.environment["DM_PAD_MAP"], "A=B")
        XCTAssertEqual(driver.state.padLayout.mode, .custom)
        XCTAssertEqual(driver.state.padLayout.output("A"), "B")
        XCTAssertTrue(driver.state.padLayout.changed("A"))
        driver.setPadSends(button: "X", to: "nonsense")
        XCTAssertNil(layout.environment["DM_PAD_MAP"]?.range(of: "X="), "an unknown button is refused")
        driver.back()
        XCTAssertNil(driver.state.mappingRow, "B in a button's choices goes back to the list")
        XCTAssertEqual(driver.state.presentedSheet, .mapping)
        driver.setPadMode(.byLabel)
        driver.refreshPadLayout()
        XCTAssertEqual(driver.state.padLayout.output("A"), "B")
        XCTAssertEqual(driver.state.padLayout.output("X"), "Y")
        driver.resetPadMapping()
        driver.refreshPadLayout()
        XCTAssertTrue(driver.state.padLayout.isDefault)
        XCTAssertNil(layout.environment["DM_PAD_MAP"])
        driver.back(); driver.back()
        XCTAssertNil(driver.state.presentedSheet, "mapping, then the menu, close in turn")
    }

    func testPairedJoyConRemainsSinglePairedControllerInList() throws {
        let pads = [ConsolePadSnapshot(id: "jc", name: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)", playerIndex: 1, battery: 0.75, charging: true)]
        let (driver, _, _) = try makeDriver(pads: pads)
        XCTAssertEqual(driver.state.controllers.map(\.name), ["Joy-Con (L/R)"])
        XCTAssertEqual(driver.state.controllers.map(\.kind), [.paired])
        XCTAssertEqual(driver.state.controllers.map(\.player), [1])
        XCTAssertEqual(driver.state.controllers.map(\.batteryPercent), [75])
    }

    func testEnteringAndLeavingConsoleModeRestoresTheWindowInOrder() async throws {
        var calls: [Bool] = []
        var finishEntering: (() -> Void)?
        let window = OffscreenWindow(size: .zero)
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, on, done in calls.append(on); if on { finishEntering = done } else { done() } }, fadeSeconds: 0.05)
        coordinator.enter()
        XCTAssertFalse(coordinator.active, "not while the guided setup shows")
        coordinator.available = true
        coordinator.enter()
        XCTAssertEqual(calls, [true], "the window starts going full screen")
        XCTAssertFalse(coordinator.active, "the console fades in only after the window finished")
        coordinator.enter()
        XCTAssertEqual(calls, [true], "entering twice does nothing")
        finishEntering?()
        XCTAssertTrue(coordinator.active)
        coordinator.exit()
        XCTAssertFalse(coordinator.active, "the console fades out first")
        XCTAssertEqual(calls, [true], "the window has not left full screen yet")
        try await Task.sleep(nanoseconds: 150_000_000)
        coordinator.toggle()
    }

    /// Console mode's Play: the launcher stays full screen while the game starts, and nothing changes the window when it quits.
    func testAGameStartsWithTheConsoleStillFullScreen() {
        var calls: [Bool] = []
        let window = ConsoleFullScreenTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isFull = true
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, on, done in calls.append(on); done() }, fadeSeconds: 0.05)
        coordinator.available = true
        coordinator.enter()
        var launched = 0
        coordinator.startGameInFullScreen { launched += 1 }
        XCTAssertEqual(launched, 1, "the game starts at once")
        XCTAssertEqual(calls, [], "the window stays full screen")
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(calls, [], "and is left alone when the game quits")
        XCTAssertTrue(coordinator.active)
    }

    func testAGameStartsFromAWindowThatLeftFullScreenAndFullScreenReturnsAfterIt() throws {
        var calls: [Bool] = []
        var active = true
        let window = ConsoleFullScreenTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        var hideBalance = 0
        let pointer = ConsolePointer(window: { window }, hide: { hideBalance += 1 }, show: { hideBalance -= 1 })
        var finishReturn: (() -> Void)?
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, on, done in
            calls.append(on)
            if on {
                finishReturn = { window.isFull = true; done() }
            } else {
                window.isFull = false
                done()
            }
        }, fadeSeconds: 0.05, pointer: pointer, appIsActive: { active })
        coordinator.available = true
        coordinator.enter()
        XCTAssertTrue(coordinator.active, "the window was full screen already")
        pointer.poll(now: 0, location: .zero, buttonDown: false, over: true)
        pointer.poll(now: 2, location: .zero, buttonDown: false, over: true)
        XCTAssertEqual(hideBalance, 1)
        var launched = 0
        coordinator.leaveFullScreenForGame { launched += 1 }
        XCTAssertEqual(calls, [false], "the window leaves full screen first")
        XCTAssertEqual(launched, 1, "the game starts after that")
        active = false
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(calls, [false], "a launcher behind another app waits")
        pointer.poll(now: 3, location: .zero, buttonDown: false, over: false)
        XCTAssertEqual(hideBalance, 1, "keep the stationary cursor hidden while waiting for activation")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(calls, [false, true], "full screen is back once the launcher is active")
        pointer.poll(now: 4, location: .zero, buttonDown: false, over: false)
        XCTAssertEqual(hideBalance, 1, "keep it hidden until the return animation actually finishes")
        try XCTUnwrap(finishReturn)()
        pointer.poll(now: 5, location: .zero, buttonDown: false, over: true)
        XCTAssertEqual(hideBalance, 1, "the cursor is still idle over the restored window")
        pointer.poll(now: 6, location: .zero, buttonDown: false, over: false)
        XCTAssertEqual(hideBalance, 0, "outside the restored window the normal cursor rule resumes")
        coordinator.leaveFullScreenForGame { launched += 1 }
        coordinator.exit()
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(calls, [false, true, false], "a console that was left is not put back into full screen")
        var windowed = 0
        coordinator.leaveFullScreenForGame { windowed += 1 }
        XCTAssertEqual(windowed, 1, "a window that is not full screen starts the game at once")
        XCTAssertEqual(calls, [false, true, false])
    }

    func testFullScreenIsAskedAgainWhenTheSystemDroppedTheFirstRequest() throws {
        var calls: [Bool] = []
        var dropped = 2
        let window = ConsoleFullScreenTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, on, done in
            calls.append(on)
            if on, dropped > 0 { dropped -= 1 } else { window.isFull = on }
            done()
        }, appIsActive: { true })
        coordinator.available = true
        coordinator.enter()
        coordinator.leaveFullScreenForGame {}
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(calls, [false, true, true, true], "two requests were dropped, the third one worked")
        XCTAssertTrue(window.isFull)
    }

    func testStaleReturnCannotReleaseTheNextGamesPointer() throws {
        let window = ConsoleFullScreenTestWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let pointer = ConsolePointer(window: { window }, hide: {}, show: {})
        var returns: [() -> Void] = []
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, on, done in
            if on { returns.append(done) } else { window.isFull = false; done() }
        }, pointer: pointer, appIsActive: { true })
        coordinator.available = true
        coordinator.enter()
        defer { coordinator.exit() }
        pointer.poll(now: 0, location: .zero, buttonDown: false, over: true)
        pointer.poll(now: 2, location: .zero, buttonDown: false, over: true)
        coordinator.leaveFullScreenForGame {}
        coordinator.resumeFullScreenAfterGame()
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(returns.count, 1, "a duplicate end notification cannot start another return")
        coordinator.leaveFullScreenForGame {}
        try XCTUnwrap(returns.first)()
        XCTAssertEqual(returns.count, 1, "an old completion cannot retry during the next game")
        pointer.poll(now: 3, location: .zero, buttonDown: false, over: false)
        XCTAssertTrue(pointer.isHidden)
        coordinator.resumeFullScreenAfterGame()
        XCTAssertEqual(returns.count, 2, "the new game can restore the window")
        window.isFull = true
        try XCTUnwrap(returns.last)()
        pointer.poll(now: 4, location: .zero, buttonDown: false, over: false)
        XCTAssertFalse(pointer.isHidden)
    }

    func testPlayWaitsForTheLaunchHookAndReportsTheEnd() async throws {
        var launches: [Launch] = []
        let (driver, _, _) = try makeDriver { launches.append($0) }
        var release: (() -> Void)?
        var ended = 0
        driver.prepareLaunch = { release = $0 }
        driver.gameEnded = { ended += 1 }
        let id = try XCTUnwrap(driver.state.games.first?.id)
        driver.play(id)
        XCTAssertTrue(launches.isEmpty, "the game is not opened before the hook says so")
        XCTAssertEqual(driver.state.starting, .preparing)
        release?()
        XCTAssertEqual(launches.count, 1)
        for _ in 0..<50 where driver.state.starting != .opening { try await Task.sleep(nanoseconds: 20_000_000) }
        driver.gameDidTerminate(pid: 4242)
        XCTAssertEqual(ended, 1)
    }

    func testControllerPromptOncePerSessionAndSetting() {
        XCTAssertTrue(ConsolePrompt.shouldShow(enabled: true, shown: false))
        XCTAssertFalse(ConsolePrompt.shouldShow(enabled: true, shown: true))
        XCTAssertFalse(ConsolePrompt.shouldShow(enabled: false, shown: false))
    }

    /// #336 part 1: the Settings switch "Start in console mode" enters the mode when the launcher first shows, no controller needed.
    func testStartInConsoleEntersOnceWhenTheLauncherFirstShows() throws {
        XCTAssertTrue(ConsolePrompt.shouldStartInConsole(setting: true, handled: false))
        XCTAssertFalse(ConsolePrompt.shouldStartInConsole(setting: false, handled: false))
        XCTAssertFalse(ConsolePrompt.shouldStartInConsole(setting: true, handled: true))

        let window = OffscreenWindow(size: .zero)
        let on = ConsoleCoordinator(window: { window }, setFullScreen: { _, _, done in done() }, fadeSeconds: 0.05, startInConsole: { true })
        XCTAssertFalse(on.active, "not before the launcher shows")
        on.available = true
        XCTAssertTrue(on.active, "entered without any controller")
        on.exit()
        on.available = false   // the guided setup again, then the launcher
        on.available = true
        XCTAssertFalse(on.active, "leaving the mode is respected until the next start")

        let off = ConsoleCoordinator(window: { window }, setFullScreen: { _, _, done in done() }, fadeSeconds: 0.05, startInConsole: { false })
        off.available = true
        XCTAssertFalse(off.active)
    }

    func testStartInConsoleWaitsForTheGuidedSetup() throws {
        let window = OffscreenWindow(size: .zero)
        let coordinator = ConsoleCoordinator(window: { window }, setFullScreen: { _, _, done in done() }, fadeSeconds: 0.05, startInConsole: { true })
        coordinator.available = false
        XCTAssertFalse(coordinator.active, "the setup is no place for the console")
        coordinator.available = true
        XCTAssertTrue(coordinator.active, "the first time the launcher shows")
    }

    func testBatteryFillFraction() {
        XCTAssertEqual(BatteryIcon.fillFraction(0.76), 0.76)
        XCTAssertEqual(BatteryIcon.fillFraction(0), 0)
        XCTAssertEqual(BatteryIcon.fillFraction(1.4), 1)
        XCTAssertEqual(BatteryIcon.fillFraction(-1), 0)
        XCTAssertEqual(BatteryIcon.fillFraction(.nan), 0)
        XCTAssertEqual(BatteryIcon.fillFraction(nil), 0)
        XCTAssertTrue(BatteryIcon.isLow(0.2))
        XCTAssertTrue(BatteryIcon.isLow(0.12))
        XCTAssertFalse(BatteryIcon.isLow(0.21))
        XCTAssertFalse(BatteryIcon.isLow(nil))
    }

    func testPlayersAreAssignedAutomaticallyInOrder() {
        func pad(_ id: String, _ player: Int?) -> ConsolePadSnapshot { ConsolePadSnapshot(id: id, name: id, category: nil, playerIndex: player) }
        let result = LiveConsoleDriver.autoAssigned([pad("a", nil), pad("b", 1), pad("c", nil), pad("d", nil)])
        XCTAssertEqual(result.map(\.playerIndex), [2, 1, 3, 4], "the next free players, never one already taken")
        let full = LiveConsoleDriver.autoAssigned([pad("a", 1), pad("b", 2), pad("c", 3), pad("d", 4), pad("e", nil)])
        XCTAssertNil(full.last?.playerIndex, "a fifth controller has no free player")
        XCTAssertEqual(LiveConsoleDriver.autoAssigned([pad("a", 3)]).map(\.playerIndex), [3], "an assigned one keeps its player")
    }

    func testDriverListsFakeControllersWithPlayers() throws {
        let pads = [ConsolePadSnapshot(id: "a", name: "Pad", category: "Xbox One", playerIndex: nil)]
        let (driver, _, _) = try makeDriver(pads: pads)
        XCTAssertEqual(driver.state.controllers.first?.player, 1, "never shown as unassigned")
    }

    func testIPhoneOnlyAndNotBuiltStatuses() throws {
        var ios = LibraryGame(titleID: titleID, name: "A")
        ios.iosAppPath = temporary.path   // any folder with an Info.plist counts as an iOS app
        try Data([0]).write(to: temporary.appendingPathComponent("Info.plist"))
        XCTAssertEqual(LiveConsoleDriver.status(of: ios, brokenMessage: "x"), .iphoneOnly)
        XCTAssertEqual(LiveConsoleDriver.platforms(of: ios), [.iphone])
        XCTAssertEqual(LiveConsoleDriver.status(of: LibraryGame(titleID: titleID, name: "B"), brokenMessage: "x"), .needsData)
        XCTAssertEqual(ConsoleGame.Status.iphoneOnly.labelKey, "console.iphoneOnly")
        XCTAssertEqual(ConsoleGame.Status.needsBuild.labelKey, "console.notBuilt")
        XCTAssertEqual(ConsoleGame.Status.needsData.labelKey, "console.needsDataBadge")
    }

    func testVersionFromMacAppIOSAppAndPlist() throws {
        XCTAssertEqual(LiveConsoleDriver.version(plist: try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.2.3"], format: .xml, options: 0)), "1.2.3")
        XCTAssertEqual(LiveConsoleDriver.version(plist: try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "7"], format: .xml, options: 0)), "7")
        XCTAssertEqual(LiveConsoleDriver.version(plist: Data([0])), "")
        let plist = { (info: [String: String]) in try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) }
        // #953: an update packed from a dump has no display version; its CFBundleShortVersionString is pack_app.py's 1.0, not what runs
        XCTAssertEqual(LiveConsoleDriver.version(plist: try plist(["CFBundleShortVersionString": "1.0", "DMPackageVersion": "v458752"])), "v458752")
        XCTAssertEqual(LiveConsoleDriver.version(plist: try plist(["CFBundleShortVersionString": "1.2.1", "DMDisplayVersion": "1.2.1", "DMPackageVersion": "v131072"])), "1.2.1")
        XCTAssertEqual(LiveConsoleDriver.version(plist: try plist(["CFBundleShortVersionString": "1.0", "DMPackageVersion": "v0"])), "", "the base game without a display version")
        let ios = temporary.appendingPathComponent("ios.app")
        try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "2.0.1"], format: .xml, options: 0).write(to: ios.appendingPathComponent("Info.plist"))
        XCTAssertEqual(LiveConsoleDriver.version(at: ios.path), "2.0.1")
        XCTAssertEqual(LiveConsoleDriver.version(at: temporary.appendingPathComponent("none.app").path), "")
    }

    func testBatteryReadingTreatsAnUnreportedLevelAsUnknown() {
        XCTAssertNil(ConsolePadSnapshot.batteryReading(level: 0, state: .unknown).level, "a DualShock 4 over Bluetooth: 0 with an unknown state")
        XCTAssertNil(ConsolePadSnapshot.batteryReading(level: 0.5, state: .unknown).level)
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0.12, state: .discharging).level, 0.12)
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0, state: .discharging).level, 0, "an explicit empty battery is real")
        let charging = ConsolePadSnapshot.batteryReading(level: 0.4, state: .charging)
        XCTAssertEqual(charging.level, 0.4)
        XCTAssertTrue(charging.charging)
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0, state: .charging).level, 0, "charging reports its real level, even a low one")
        let full = ConsolePadSnapshot.batteryReading(level: 0, state: .full)
        XCTAssertEqual(full.level, 1, "full: the full battery")
        XCTAssertFalse(full.charging, "full does not imply a charging cable (#1033)")
        let topped = ConsolePadSnapshot.batteryReading(level: 1.0, state: .charging)
        XCTAssertEqual(topped.level, 1)
        XCTAssertTrue(topped.charging)
        XCTAssertNil(ConsolePadSnapshot.batteryReading(level: 1, state: .unknown).level, "no guess of full for a pad that reports no state")
        let pad = ConsolePadSnapshot(id: "a", name: "DUALSHOCK 4", category: "DualShock 4", playerIndex: 1, battery: nil).controller
        XCTAssertNil(pad.battery)
        XCTAssertNil(pad.batteryPercent, "no percentage, so no red 0%")
    }

    /// HID report 0x30 byte 2 → quarter steps; a pair shows the lower half (#1811).
    func testJoyConHIDBatteryNibbleAndPairedMinimum() {
        XCTAssertEqual(JoyConBattery.reading(fromBatteryByte: 0x80).level, 1)
        XCTAssertEqual(JoyConBattery.reading(fromBatteryByte: 0x60).level, 0.75)
        XCTAssertEqual(JoyConBattery.reading(fromBatteryByte: 0x40).level, 0.5)
        XCTAssertEqual(JoyConBattery.reading(fromBatteryByte: 0x20).level, 0.25)
        XCTAssertEqual(JoyConBattery.reading(fromBatteryByte: 0x00).level, 0)
        XCTAssertTrue(JoyConBattery.reading(fromBatteryByte: 0x41).charging)
        XCTAssertFalse(JoyConBattery.reading(fromBatteryByte: 0x40).charging)
        XCTAssertEqual(JoyConBattery.side(productID: 0x2006), .left)
        XCTAssertEqual(JoyConBattery.side(productID: 0x2007), .right)
        XCTAssertNil(JoyConBattery.side(productID: 0x2009))
        var levels: [String: (level: Double, charging: Bool)] = [
            "Joy-Con (L)": (0.5, false),
            "Joy-Con (R)": (0.25, true),
        ]
        levels["Joy-Con (L/R)"] = (min(0.5, 0.25), true)
        let driver = LiveConsoleDriver(
            library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
            controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
            repo: { "" }, lang: { .en }, labels: { L10n.string($0, .en) },
            pads: { [ConsolePadSnapshot(id: "pair", name: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)",
                                        playerIndex: 1, battery: nil)] },
            joyBattery: { name in levels[name] },
            observeSystem: false)
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 25, "pair shows the lower half")
        XCTAssertTrue(driver.state.controllers.first?.charging == true)
    }

    /// A paired Joy-Con (L/R): GameController leaves batteryLevel at its default 0 with .discharging forever (confirmed on macOS
    /// against a live pair next to a Pro Controller that reports 100 % charging). That must not draw a red 0%.
    func testPairedJoyConDefaultZeroIsTreatedAsUnknown() {
        XCTAssertTrue(ConsolePadSnapshot.isPairedJoyCon("Nintendo Switch Joy-Con (L/R)"))
        XCTAssertTrue(ConsolePadSnapshot.isPairedJoyCon("Nintendo Switch JoyCon (L/R)"))
        XCTAssertFalse(ConsolePadSnapshot.isPairedJoyCon("Nintendo Switch Joy-Con (L)"))
        XCTAssertFalse(ConsolePadSnapshot.isPairedJoyCon("Switch Pro Controller"))
        XCTAssertNil(ConsolePadSnapshot.batteryReading(level: 0, state: .discharging, category: "Nintendo Switch Joy-Con (L/R)").level,
                     "paired Joy-Con default 0 + discharging is not a real empty battery")
        XCTAssertNil(ConsolePadSnapshot.batteryReading(level: 0, state: .discharging, category: "Nintendo Switch JoyCon (L/R)").level)
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0, state: .discharging, category: "Nintendo Switch Joy-Con (L)").level, 0,
                       "a lone Joy-Con keeps an explicit empty reading")
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0.75, state: .discharging, category: "Nintendo Switch Joy-Con (L/R)").level, 0.75,
                       "a real paired reading still shows")
        XCTAssertEqual(ConsolePadSnapshot.batteryReading(level: 0, state: .charging, category: "Nintendo Switch Joy-Con (L/R)").level, 0,
                       "charging keeps its level")
        let hidden = ConsolePadSnapshot(id: "jc", name: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)",
                                        playerIndex: 2, battery: nil).controller
        XCTAssertNil(hidden.batteryPercent, "ConsoleBattery draws nothing: no red 0%")
    }

    func testIdentifyUsesWhatTheControllerHasInOrder() {
        XCTAssertEqual(IdentifyPlan.actions(playerLights: true, lightBar: true, rumble: true), [.playerLights, .lightBar, .rumble])
        XCTAssertEqual(IdentifyPlan.actions(playerLights: false, lightBar: true, rumble: true), [.lightBar, .rumble], "a DualShock 4: light bar and rumble")
        XCTAssertEqual(IdentifyPlan.actions(playerLights: false, lightBar: false, rumble: true), [.rumble])
        XCTAssertEqual(IdentifyPlan.actions(playerLights: false, lightBar: false, rumble: false), [], "nothing to do: the button is hidden")
        var pad = ConsolePadSnapshot(id: "a", name: "x", category: nil, playerIndex: 1)
        XCTAssertTrue(pad.controller.canIdentify)
        pad.canIdentify = false
        XCTAssertFalse(pad.controller.canIdentify)
    }

    func testSelectButtonGlyphAndInput() {
        XCTAssertEqual(ConsoleInput(.select), .quickMenu, "in console mode Select opens the quick menu (#816)")
        XCTAssertEqual(ConsoleInput(.plus), .menu, "so does the menu button")
        XCTAssertEqual(ConsoleInput(.y), .options, "Y opens a game's options")
        XCTAssertEqual(ConsoleGlyphs.Role.select.element, .select)
        XCTAssertEqual(ConsoleGlyphs(family: .playStation, reported: [.select: "square.and.arrow.up"]).glyph(for: .select), .symbol("square.and.arrow.up"), "the controller's own symbol")
        for family in [ConsoleGlyphs.Family.xbox, .playStation, .nintendo, .neutral] {
            XCTAssertEqual(ConsoleGlyphs(family: family).glyph(for: .select), .symbol("minus.circle"), "\(family) reporting nothing")
        }
        XCTAssertEqual(ConsoleGlyphs.keyboard.glyph(for: .select), .key("\u{2325}\u{2318}K"))
    }

    /// Two fake controllers connecting one after the other: each is published as soon as the connect notification arrives and takes
    /// the next free player, in connection order.
    func testConnectNotificationPublishesTheNewControllerAtOnce() async throws {
        var current = [ConsolePadSnapshot(id: "first", name: "First", category: "DualShock 4", playerIndex: nil)]
        let library = GameLibrary(file: temporary.appendingPathComponent("library.json"))
        let driver = LiveConsoleDriver(launchGracePeriod: 0, library: library, controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
                                       repo: { "" }, lang: { .en }, labels: { $0 }, pads: { current }, artwork: { _, _ in nil }, observeSystem: true)
        XCTAssertEqual(driver.state.controllers.map(\.id), ["first"])
        XCTAssertEqual(driver.state.controllers.map(\.player), [1])
        current.append(ConsolePadSnapshot(id: "second", name: "Second", category: "Wired", playerIndex: nil))
        NotificationCenter.default.post(name: .GCControllerDidConnect, object: nil)
        for _ in 0..<50 where driver.state.controllers.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(driver.state.controllers.map(\.id), ["first", "second"], "published at once, not at the next tick")
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2])
        current.removeFirst()
        NotificationCenter.default.post(name: .GCControllerDidDisconnect, object: nil)
        for _ in 0..<50 where driver.state.controllers.count > 1 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(driver.state.controllers.map(\.id), ["second"])
    }

    func testInputFromASecondControllerIsNotHiddenByTheFirst() {
        var edges = LauncherGamepad.Edges()
        XCTAssertEqual(edges.changes(controller: "one", state: [("a", true, .a)]).pressed, [.a])
        XCTAssertEqual(edges.changes(controller: "one", state: [("a", true, .a)]).pressed, [], "held on the same controller: no repeat")
        XCTAssertEqual(edges.changes(controller: "two", state: [("a", true, .a)]).pressed, [.a], "the same button on another controller still counts")
        XCTAssertEqual(edges.changes(controller: "one", state: [("a", false, .a)]).released, [.a])
        XCTAssertEqual(edges.changes(controller: "two", state: [("select", true, .select)]).pressed, [.select])
    }

    func testBatteryFillStaysInsideTheOutline() {
        for height: CGFloat in [10, 12, 13, 16] {
            for level in [0, 0.12, 0.65, 1.0] as [Double] {
                let g = BatteryIcon.geometry(height: height, level: level)
                XCTAssertTrue(g.inner.contains(g.fill) || g.fill.width == 0, "height \(height) level \(level): \(g.fill) in \(g.inner)")
                XCTAssertTrue(g.outer.contains(g.inner))
                XCTAssertEqual(g.inner.minX - g.outer.minX, 2, "the stroke and a 1 point gap on every side")
                XCTAssertEqual(g.outer.maxY - g.inner.maxY, 2)
                XCTAssertEqual(g.fill.minX, g.inner.minX, "leading-aligned")
                XCTAssertLessThanOrEqual(g.fill.width, g.inner.width)
                XCTAssertGreaterThanOrEqual(g.nub.minX, g.outer.maxX, "the nub sits outside the body, to the right")
                XCTAssertEqual(g.innerRadius, max(0, g.outerRadius - 2))
                XCTAssertEqual(g.fill.width * 2, (g.fill.width * 2).rounded(), "snapped to whole pixels at 2x")
            }
        }
        let half = BatteryIcon.geometry(height: 12, level: 0.5)
        XCTAssertEqual(half.fill.width, (half.inner.width * 0.5 * 2).rounded() / 2)
        XCTAssertEqual(BatteryIcon.geometry(height: 12, level: nil).fill.width, 0)
    }

    // MARK: Player assignment

    private func twoPadDriver(merge: Bool) -> (LiveConsoleDriver, ControlLayout) {
        let layout = ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests"))
        layout.padMerge = merge
        let pads = [ConsolePadSnapshot(id: "xbox", name: "Xbox Wireless Controller", category: "Xbox One", playerIndex: nil),
                    ConsolePadSnapshot(id: "ds4", name: "DUALSHOCK 4", category: "DualShock 4", playerIndex: nil)]
        let driver = LiveConsoleDriver(launchGracePeriod: 0, library: GameLibrary(file: temporary.appendingPathComponent("library.json")), controls: layout, repo: { "" }, lang: { .en },
                                       labels: { $0 }, pads: { pads }, artwork: { _, _ in nil }, observeSystem: false)
        driver.captureSeconds = 0.2
        driver.openControllers()
        return (driver, layout)
    }

    func testPickingAPlayerTurnsMergeOffAndTheNextPressAssignsIt() {
        let (driver, layout) = twoPadDriver(merge: true)
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2], "assigned on connect whatever the merge")
        driver.requestPlayer(2)
        XCTAssertFalse(layout.padMerge, "merge is switched off by choosing a player")
        XCTAssertFalse(driver.state.padMerge)
        XCTAssertEqual(driver.state.toast?.message, "Each controller is now its own player.")
        XCTAssertEqual(driver.state.assigningPlayer, 2)
        // a press from the first controller: taken as the answer, never used to navigate
        XCTAssertTrue(driver.consumePress(controllerID: "xbox", isBack: false))
        XCTAssertEqual(driver.state.controllers.map(\.player), [2, 1], "the pressed one is P2, the holder of P2 got the freed P1")
        XCTAssertNil(driver.state.assigningPlayer, "capture ended")
        XCTAssertEqual(driver.state.toast?.message, "Xbox Wireless Controller is player 2")
        XCTAssertFalse(driver.consumePress(controllerID: "ds4", isBack: false), "no capture any more: the press navigates")
    }

    func testBackCancelsAssignmentAndPressesFromTheOtherControllerAreIgnoredForARow() {
        let (driver, _) = twoPadDriver(merge: false)
        driver.requestPlayer(3)
        XCTAssertTrue(driver.consumePress(controllerID: "ds4", isBack: true))
        XCTAssertNil(driver.state.assigningPlayer)
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2], "nothing changed")
        driver.requestAssignment(controllerID: "ds4")
        XCTAssertTrue(driver.consumePress(controllerID: "xbox", isBack: false), "taken but ignored: the row chose the other controller")
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2])
        XCTAssertNotNil(driver.state.assigningPlayer)
        XCTAssertTrue(driver.consumePress(controllerID: "ds4", isBack: false))
        XCTAssertEqual(driver.state.controllers.first { $0.id == "ds4" }?.player, 2, "the row's own player")
    }

    func testAssignmentTimesOut() async throws {
        let (driver, _) = twoPadDriver(merge: false)
        driver.requestPlayer(4)
        XCTAssertNotNil(driver.state.assigningPlayer)
        for _ in 0..<50 where driver.state.assigningPlayer != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(driver.state.assigningPlayer)
        XCTAssertEqual(driver.state.toast?.message, "No button was pressed. Choose a player to try again.")
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2])
    }


    // MARK: Hardware placeholders and reconnects

    private func liveDriver(pads: @escaping () -> [ConsolePadSnapshot]) -> LiveConsoleDriver {
        LiveConsoleDriver(launchGracePeriod: 0, library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
                          controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
                          repo: { "" }, lang: { .en }, labels: { $0 }, pads: pads, artwork: { _, _ in nil }, observeSystem: false)
    }




    /// Connect, disconnect, connect the same controller again as a new instance: it is listed again with its player, and the battery
    /// comes from the new instance (unknown first, then the real level).
    func testReconnectShowsTheControllerAgainWithItsPlayerAndFreshBattery() {
        var list = [ConsolePadSnapshot(id: "first", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil, battery: 0.65),
                    ConsolePadSnapshot(id: "other", name: "Xbox Wireless Controller", category: "Xbox One", playerIndex: nil, battery: 0.5)]
        let driver = liveDriver { list }
        driver.refreshControllers(announce: false)
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2])
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 65)
        list.removeFirst()   // unplugged
        driver.controllerListChanged(connectedName: nil, disconnectedName: "DUALSHOCK 4 Wireless Controller")
        XCTAssertEqual(driver.state.controllers.map(\.name), ["Xbox Wireless Controller"])
        // plugged in again: a new instance, a new id, nothing known about its battery yet
        list = [ConsolePadSnapshot(id: "second", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil, battery: nil)]
            + [ConsolePadSnapshot(id: "other", name: "Xbox Wireless Controller", category: "Xbox One", playerIndex: nil, battery: 0.5)]
        driver.controllerListChanged(connectedName: "DUALSHOCK 4 Wireless Controller", disconnectedName: nil)
        XCTAssertEqual(driver.state.controllers.count, 2, "it appears again")
        let back = driver.state.controllers.first { $0.id == "second" }
        XCTAssertEqual(back?.player, 1, "its old player comes back")
        XCTAssertNil(back?.battery, "unknown at first: the outline")
        list[0].battery = 0.64
        driver.refreshControllers(announce: false)
        XCTAssertEqual(driver.state.controllers.first { $0.id == "second" }?.batteryPercent, 64, "the next read picks up the real level")
    }





    /// The Xbox and DualShock 4 together: both listed from the start with their own player, each with its own battery. One is unplugged
    /// and plugged in again (a new instance) while the other stays, and neither loses its battery or player.
    func testTwoControllersTogetherAndOneReconnects() {
        var list = [ConsolePadSnapshot(id: "ds4", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil, battery: nil),
                    ConsolePadSnapshot(id: "xbox", name: "Xbox Wireless Controller", category: "Xbox One", playerIndex: nil, battery: 0.8)]
        let driver = LiveConsoleDriver(launchGracePeriod: 0, library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
                                       controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
                                       repo: { "" }, lang: { .en }, labels: { $0 }, pads: { list }, artwork: { _, _ in nil }, observeSystem: false)
        XCTAssertEqual(driver.state.controllers.map(\.id), ["ds4", "xbox"], "both appear together")
        XCTAssertEqual(driver.state.controllers.map(\.player), [1, 2])
        XCTAssertEqual(driver.state.controllers.map(\.batteryPercent), [nil, 80], "nothing usable for the first one yet")
        list[0].battery = 0.65   // the DualShock's battery arrives on the 2 second read
        driver.refreshControllers(announce: false)
        XCTAssertEqual(driver.state.controllers.map(\.batteryPercent), [65, 80])
        // the DualShock goes away and comes back as a new instance, the Xbox stays
        let xbox = list[1]
        list = [xbox]
        driver.controllerListChanged(connectedName: nil, disconnectedName: "DUALSHOCK 4 Wireless Controller")
        XCTAssertEqual(driver.state.controllers.map(\.id), ["xbox"])
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 80, "the other controller is untouched")
        list = [ConsolePadSnapshot(id: "ds4-again", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil, battery: nil), xbox]
        driver.controllerListChanged(connectedName: "DUALSHOCK 4 Wireless Controller", disconnectedName: nil)
        XCTAssertEqual(Set(driver.state.controllers.map(\.id)), ["ds4-again", "xbox"], "both listed again")
        XCTAssertEqual(driver.state.controllers.first { $0.id == "ds4-again" }?.player, 1, "its old player is back")
        XCTAssertNil(driver.state.controllers.first { $0.id == "ds4-again" }?.battery, "nothing carried over from the old instance")
        XCTAssertEqual(driver.state.controllers.first { $0.id == "xbox" }?.batteryPercent, 80)
        list[0].battery = 0.64
        driver.refreshControllers(announce: false)
        XCTAssertEqual(driver.state.controllers.first { $0.id == "ds4-again" }?.batteryPercent, 64)
    }

    /// Controller entries come from GameController instances only: no IOKit or HID source can add a phantom entry (a second HID
    /// interface of one pad once showed up as "GamePad-1"), and with no controllers the list stays empty.
    func testOnlyGameControllerInstancesProduceControllerEntries() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/NX2Apple")
        for name in ["LiveConsoleDriver.swift", "Gamepad.swift", "ConsoleState.swift", "ConsoleControllersView.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for forbidden in ["IOKit", "IOHID", "IOService"] { XCTAssertFalse(text.contains(forbidden), "\(name) uses \(forbidden)") }
        }
        let driver = liveDriver { [] }
        driver.refreshControllers(announce: false)
        XCTAssertTrue(driver.state.controllers.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sources.appendingPathComponent("HIDControllerWatcher.swift").path))
    }

    func testNothingIsShownWithoutAUsableBatteryReading() {
        // unknown or 0 with an unknown state, and no battery object: no level, no percentage
        for reading in [ConsolePadSnapshot.batteryReading(level: 0, state: .unknown), ConsolePadSnapshot.batteryReading(level: 0.4, state: .unknown)] {
            XCTAssertNil(reading.level)
            XCTAssertFalse(reading.charging)
        }
        let none = ConsolePadSnapshot(id: "a", name: "Pad", category: nil, playerIndex: 1, battery: nil).controller
        XCTAssertNil(none.batteryPercent, "ConsoleBattery draws nothing for this")
        XCTAssertFalse(none.charging)
        let known = ConsolePadSnapshot(id: "b", name: "Pad", category: nil, playerIndex: 1, battery: 0.65).controller
        XCTAssertEqual(known.batteryPercent, 65)
    }

    /// A fake battery object whose key-value observable properties change: the list follows without waiting for a read.
    @objc final class FakeBattery: NSObject {
        @objc dynamic var batteryLevel: Float = 0
        @objc dynamic var batteryState: Int = 0
    }

    func testBatteryChangesArriveThroughKeyValueObserving() async throws {
        let fake = FakeBattery()
        let driver = liveDriver { [ConsolePadSnapshot(id: "ds4", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil,
                                                      battery: fake.batteryState == 1 ? Double(fake.batteryLevel) : nil)] }
        driver.watchBattery(id: "ds4", object: fake)
        XCTAssertNil(driver.state.controllers.first?.battery)
        fake.batteryState = 1; fake.batteryLevel = 0.64
        for _ in 0..<50 where driver.state.controllers.first?.batteryPercent != 64 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 64, "published from the KVO change, not a timer")
        fake.batteryLevel = 0.62
        for _ in 0..<50 where driver.state.controllers.first?.batteryPercent != 62 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 62)
    }

    /// The pad reports no battery until the host sends it an output (the DS4 Bluetooth protocol): the driver sends the player once per
    /// assignment right after connecting, and the battery is known on the next read.
    func testPlayerOutputOnConnectMakesTheBatteryAppear() async throws {
        var wroteOutput = false
        var sent: [(String, Int)] = []
        let driver = LiveConsoleDriver(launchGracePeriod: 0, library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
                                       controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
                                       repo: { "" }, lang: { .en }, labels: { $0 },
                                       pads: { [ConsolePadSnapshot(id: "g7", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil, battery: wroteOutput ? 0.72 : nil)] },
                                       artwork: { _, _ in nil }, observeSystem: false,
                                       playerOutput: { id, player in sent.append((id, player)); wroteOutput = true })   // the fake pad only reports a battery after an output
        XCTAssertEqual(sent.map(\.1), [1], "the player is written once, right on connect")
        XCTAssertNil(driver.state.controllers.first?.battery, "unknown until the output has been sent")
        for _ in 0..<80 where driver.state.controllers.first?.batteryPercent != 72 { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertEqual(driver.state.controllers.first?.batteryPercent, 72, "known on the read after the output")
        driver.refreshControllers(announce: false)
        XCTAssertEqual(sent.count, 1, "not sent again for the same assignment")
        XCTAssertEqual(LiveConsoleDriver.playerLightColor(1).blue, 1.0)
        XCTAssertNotEqual(LiveConsoleDriver.playerLightColor(2).red, LiveConsoleDriver.playerLightColor(3).red)
    }

    /// GameController posts the connect notification two or three times for one connect, and the disconnect twice: one entry, one
    /// toast, one set of light writes, one reassignment.
    func testRepeatedConnectAndDisconnectNotificationsAreIdempotent() {
        var list: [ConsolePadSnapshot] = []
        var writes: [(String, Int)] = []
        let driver = LiveConsoleDriver(launchGracePeriod: 0, library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
                                       controls: ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests")),
                                       repo: { "" }, lang: { .en }, labels: { $0 }, pads: { list }, artwork: { _, _ in nil }, observeSystem: false,
                                       playerOutput: { writes.append(($0, $1)) })
        var sounds: [NoticeSounds.Event] = []
        driver.playNoticeSound = { event, _ in sounds.append(event) }
        list = [ConsolePadSnapshot(id: "pad", name: "DUALSHOCK 4 Wireless Controller", category: "DualShock 4", playerIndex: nil)]
        XCTAssertTrue(driver.handleConnection(id: "pad", name: "DUALSHOCK 4 Wireless Controller", connected: true), "the first connect counts")
        let toast = driver.state.toast
        XCTAssertNotNil(toast)
        XCTAssertFalse(driver.handleConnection(id: "pad", name: "DUALSHOCK 4 Wireless Controller", connected: true))
        XCTAssertFalse(driver.handleConnection(id: "pad", name: "DUALSHOCK 4 Wireless Controller", connected: true))
        XCTAssertEqual(driver.state.toast, toast, "no second toast")
        XCTAssertEqual(driver.state.controllers.map(\.id), ["pad"], "one entry")
        XCTAssertEqual(driver.state.controllers.map(\.player), [1], "assigned once")
        XCTAssertEqual(writes.count, 1, "one light and player write")
        XCTAssertEqual(sounds.count, 1)
        XCTAssertEqual(sounds.first, .controllerConnected)
        list = []
        XCTAssertTrue(driver.handleConnection(id: "pad", name: "DUALSHOCK 4 Wireless Controller", connected: false))
        let gone = driver.state.toast
        XCTAssertFalse(driver.handleConnection(id: "pad", name: "DUALSHOCK 4 Wireless Controller", connected: false))
        XCTAssertEqual(driver.state.toast, gone, "no second disconnect toast")
        XCTAssertTrue(driver.state.controllers.isEmpty)
        XCTAssertEqual(sounds, [.controllerConnected, .controllerDisconnected])
    }

    func testPairedJoyConDoesNotRepeatPlayerOutputAcrossRereads() {
        var hardwarePlayerIndex: Int? = 1
        var writes: [(String, Int)] = []
        let layout = ControlLayout(defaults: TestDefaults.make("ConsoleLiveTests"))
        let driver = LiveConsoleDriver(
            library: GameLibrary(file: temporary.appendingPathComponent("library.json")),
            controls: layout, repo: { "" }, lang: { .en }, labels: { $0 },
            pads: {
                [ConsolePadSnapshot(id: "jc", name: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)", playerIndex: hardwarePlayerIndex)]
            },
            artwork: { _, _ in nil }, observeSystem: false,
            playerOutput: { id, player in
                writes.append((id, player))
                hardwarePlayerIndex = player
            })
        XCTAssertEqual(driver.state.controllers.map(\.id), ["jc"])
        XCTAssertEqual(driver.state.controllers.map(\.player), [1])
        let initialWrites = writes.count

        for _ in 0..<5 {
            driver.refreshControllers(announce: false)
            XCTAssertEqual(driver.state.controllers.map(\.player), [1])
            XCTAssertEqual(writes.count, initialWrites, "no new player output writes when nothing changed")
        }
    }
}

private final class ConsoleFullScreenTestWindow: NSWindow {
    var isFull = true
    override var styleMask: NSWindow.StyleMask {
        get { isFull ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue.subtracting(.fullScreen) }
    }
}
