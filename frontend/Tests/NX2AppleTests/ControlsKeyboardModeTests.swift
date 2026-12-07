import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher
import NXModel

@MainActor final class ControlsKeyboardModeTests: IsolatedDefaultsTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = TestDefaults.make("nxnative-kbd-mode-tests")
    }

    func testKeyboardPlayerModeParsingAndEnvValue() {
        XCTAssertEqual(KeyboardPlayerMode.from(stored: nil), .shared)
        XCTAssertEqual(KeyboardPlayerMode.from(stored: ""), .shared)
        XCTAssertEqual(KeyboardPlayerMode.from(stored: "default"), .shared)
        XCTAssertEqual(KeyboardPlayerMode.from(stored: "separate"), .separate)
        XCTAssertEqual(KeyboardPlayerMode.from(stored: "each"), .perKeyboard)
        XCTAssertEqual(KeyboardPlayerMode.from(stored: "unknown"), .shared)

        XCTAssertNil(KeyboardPlayerMode.shared.envValue)
        XCTAssertEqual(KeyboardPlayerMode.separate.envValue, "separate")
        XCTAssertEqual(KeyboardPlayerMode.perKeyboard.envValue, "each")
    }

    func testControlLayoutPersistenceAndEnvironment() {
        let layout = ControlLayout(defaults: defaults)
        XCTAssertEqual(layout.keyboardPlayerMode, .shared)
        XCTAssertNil(layout.environment["DM_KBD_PLAYER"])
        XCTAssertTrue(layout.isDefault)
        XCTAssertEqual(layout.changeCount, 0)

        layout.keyboardPlayerMode = .separate
        XCTAssertEqual(layout.environment["DM_KBD_PLAYER"], "separate")
        XCTAssertTrue(layout.isDefault, "keyboardPlayerMode is not a keymap/padmap layout change")
        XCTAssertEqual(layout.changeCount, 0)

        let reloaded = ControlLayout(defaults: defaults)
        XCTAssertEqual(reloaded.keyboardPlayerMode, .separate)
        XCTAssertEqual(reloaded.environment["DM_KBD_PLAYER"], "separate")

        reloaded.keyboardPlayerMode = .perKeyboard
        XCTAssertEqual(ControlLayout(defaults: defaults).keyboardPlayerMode, .perKeyboard)
        XCTAssertEqual(reloaded.environment["DM_KBD_PLAYER"], "each")

        reloaded.padMerge = true
        XCTAssertEqual(reloaded.environment["DM_PAD_MERGE"], "1")
        XCTAssertNil(reloaded.environment["DM_KBD_PLAYER"], "padMerge overrides keyboardPlayerMode")

        reloaded.padMerge = false
        XCTAssertEqual(reloaded.environment["DM_KBD_PLAYER"], "each")
    }

    func testConsoleLauncherDriverSyncsKeyboardPlayerMode() {
        let layout = ControlLayout(defaults: defaults)
        let driver = LauncherControllerDriver(layout: layout)
        XCTAssertEqual(driver.state.keyboardPlayerMode, .shared)

        driver.setKeyboardPlayerMode(.perKeyboard)
        XCTAssertEqual(layout.keyboardPlayerMode, .perKeyboard)
        XCTAssertEqual(driver.state.keyboardPlayerMode, .perKeyboard)

        layout.keyboardPlayerMode = .separate
        XCTAssertEqual(driver.state.keyboardPlayerMode, .separate)
    }

    func testGameStartEnvironmentKeyboardPlayerModePrecedence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-kbd-gamestart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        let domain = TestPreferences.domain(in: tmp, "kbd-gamestart")
        let appURL = tmp.appendingPathComponent("SampleGame.app")
        let contents = appURL.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": domain,
            "DMSaveSyncChoice": 1,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        addTeardownBlock {
            CFPreferencesSetAppValue("launcher.DM_KBD_PLAYER" as CFString, nil, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }

        let library = GameLibrary(defaults: defaults)
        let game = LibraryGame(titleID: "0100000000010000", name: "Sample", appPath: appURL.path)
        let controls = ControlLayout(defaults: defaults)
        let labels: (String) -> String = { L10n.string($0, .en) }

        // 1. Shared (default): DM_KBD_PLAYER not injected
        controls.keyboardPlayerMode = .shared
        let sharedEnv = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertNil(sharedEnv["DM_KBD_PLAYER"])

        // 2. Separate: injected
        controls.keyboardPlayerMode = .separate
        let separateEnv = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertEqual(separateEnv["DM_KBD_PLAYER"], "separate")

        // 3. Per keyboard: injected as "each"
        controls.keyboardPlayerMode = .perKeyboard
        let eachEnv = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertEqual(eachEnv["DM_KBD_PLAYER"], "each")

        // 4. padMerge on: DM_KBD_PLAYER not injected
        controls.padMerge = true
        let mergeEnv = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertEqual(mergeEnv["DM_PAD_MERGE"], "1")
        XCTAssertNil(mergeEnv["DM_KBD_PLAYER"])
        controls.padMerge = false

        // 5. Per-game SavedChoices explicit override: global DM_KBD_PLAYER is not injected so app reads its own saved choice
        CFPreferencesSetAppValue("launcher.DM_KBD_PLAYER" as CFString, "separate" as CFString, domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
        let overriddenEnv = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertNil(overriddenEnv["DM_KBD_PLAYER"], "explicit per-game SavedChoices must take precedence over global keyboardPlayerMode")

        // 6. nxkit app: DM_KBD_PLAYER never injected
        let nxkitApp = tmp.appendingPathComponent("NxkitGame.app")
        let nxkitContents = nxkitApp.appendingPathComponent("Contents")
        let nxkitMacOS = nxkitContents.appendingPathComponent("MacOS")
        let nxkitResources = nxkitContents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: nxkitMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nxkitResources.appendingPathComponent("nxkit"), withIntermediateDirectories: true)
        let nxkitHost = nxkitMacOS.appendingPathComponent(NxkitBuilder.hostName)
        try Data("#!/bin/sh\n".utf8).write(to: nxkitHost)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nxkitHost.path)
        let nxkitPlist: [String: Any] = [
            "CFBundleIdentifier": "org.nxkit.game.0100000000010001",
            "CFBundleExecutable": NxkitBuilder.hostName,
            "CFBundlePackageType": "APPL",
            "DMUpstream": "nxkit",
            "DMTitleID": "0100000000010001",
        ]
        try PropertyListSerialization.data(fromPropertyList: nxkitPlist, format: .xml, options: 0)
            .write(to: nxkitContents.appendingPathComponent("Info.plist"))
        XCTAssertTrue(NxkitLaunch.isNxkit(app: nxkitApp.path), "fixture must be recognized as an nxkit bundle")
        let nxkitGame = LibraryGame(titleID: "0100000000010001", name: "NxkitSample", appPath: nxkitApp.path)
        let nxkitEnv = GameStart.environment(for: nxkitGame, library: library, controls: controls, repo: "", labels: labels, defaults: defaults)
        XCTAssertNil(nxkitEnv["DM_KBD_PLAYER"], "nxkit games must never receive DM_KBD_PLAYER")
    }

    func testAllTenLanguagesHaveKeyboardModeAndFocusPauseStringsWithoutSemicolons() {
        let requiredKeys = [
            "controls.kbdMode",
            "controls.kbdMode.note.shared",
            "controls.kbdMode.note.separate",
            "controls.kbdMode.note.perKeyboard",
            "controls.kbdMode.mergeOverride",
            "controls.kbdMode.inputMonitoringTitle",
            "controls.kbdMode.inputMonitoringNeeded",
            "controls.kbdMode.inputMonitoringGranted",
            "controls.kbdMode.openSettings",
            "launch.set.DM_KBD_PLAYER",
            "launch.set.DM_KBD_PLAYER.note",
            "launch.opt.DM_KBD_PLAYER.default",
            "launch.opt.DM_KBD_PLAYER.separate",
            "launch.opt.DM_KBD_PLAYER.each",
            "launch.set.DM_PAUSE_ON_FOCUS_LOSS",
            "launch.set.DM_PAUSE_ON_FOCUS_LOSS.note",
            "macMenu.window.pauseWhenUnfocused",
        ]
        XCTAssertEqual(Lang.all.count, 10)
        for lang in Lang.all {
            let catalog = L10n.catalogs[lang.code] ?? [:]
            for key in requiredKeys {
                let value = catalog[key] ?? ""
                XCTAssertFalse(value.isEmpty, "missing \(key) in \(lang.code)")
                XCTAssertFalse(value.contains(";"), "ASCII semicolon in \(lang.code).\(key): \(value)")
                XCTAssertFalse(value.contains("；"), "CJK semicolon in \(lang.code).\(key): \(value)")
            }
        }
    }

    /// Opt-in offscreen capture of Settings > Controls with Per keyboard selected and Input Monitoring prompt visible.
    /// Run with: NX_KBD_CAPTURE_DIR=<dir> swift test --package-path frontend --filter ControlsKeyboardModeTests/testCaptureKeyboardModeUI
    func testCaptureKeyboardModeUI() throws {
        guard let directory = ProcessInfo.processInfo.environment["NX_KBD_CAPTURE_DIR"] else {
            throw XCTSkip("Set NX_KBD_CAPTURE_DIR to capture Controls > Keyboard mode UI")
        }
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)

        for (lang, filename) in [(Lang.zh, "controls_kbd_mode_zh.png"), (Lang.en, "controls_kbd_mode_en.png")] {
            let localDefaults = GalleryDefaults.make("nx.capture.kbd.\(lang.code)")
            let stores = LauncherStores(defaults: localDefaults)
            stores.localizer.lang = lang
            let library = GameLibrary(defaults: localDefaults)
            let padFocus = PadFocus()
            let view = AnyView(
                SettingsPage(
                    build: stores.build,
                    updates: stores.appUpdates,
                    repo: stores.repo,
                    engine: stores.engineSync,
                    dependencies: stores.dependencies,
                    library: library,
                    players: stores.players,
                    sticks: stores.sticks,
                    saveSettings: stores.saveSettings,
                    controlChanges: 2,
                    padMerge: .constant(false),
                    keyboardMode: .constant(.perKeyboard),
                    inputMonitoringGrantedOverride: false,
                    category: .constant(.controls)
                )
                .frame(width: 960, height: 820)
                .background(LauncherPalette.background)
                .environmentObject(stores.localizer)
                .environmentObject(padFocus)
                .environment(\.colorScheme, .dark)
            )
            let png = try XCTUnwrap(GalleryRenderer.png(view: view, size: CGSize(width: 960, height: 820), titled: false, settle: 0.4))
            try png.write(to: output.appendingPathComponent(filename))
        }
    }
}
