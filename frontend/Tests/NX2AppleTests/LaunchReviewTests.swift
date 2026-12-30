import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
import NXLauncher
import NXModel

@MainActor final class LaunchReviewTests: IsolatedDefaultsTestCase {
    private let titleID = "0100000000001094"
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var app: URL { root.appendingPathComponent("Sample.app") }
    private var dm: URL { app.appendingPathComponent("Contents/Resources/dm") }
    private var domain: String { TestPreferences.domain(in: root, "options") }

    private func fixture(modern: Bool = true, capable: Bool = true) throws -> (GameLibrary, LibraryGame) {
        let bin = app.appendingPathComponent("Contents/MacOS")
        for dir in [bin, dm] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        for name in ["nxnative", "dmhost"] {
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: bin.appendingPathComponent(name).path)
        }
        let directory = root, preferences = domain
        addTeardownBlock {
            CFPreferencesAppSynchronize(preferences as CFString)
            try? FileManager.default.removeItem(at: directory)
        }
        var info: [String: Any] = ["CFBundleIdentifier": domain, "CFBundleExecutable": "nxnative", "DMTitleID": titleID,
                                   "DMDisplayVersion": "1.2.0", "DMCommit": "abcdef123456", "DMChain": "123456abcdef"]
        if modern { info["DMSaveSyncChoice"] = 1 }
        if capable {
            info["DMLauncherCommands"] = ["update-prewarm"]
            try Data().write(to: dm.appendingPathComponent("c1_full.tsv"))
        }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("# BUILD_ID\t11112222333344445555666677778888\n".utf8).write(to: dm.appendingPathComponent("main.fixups.tsv"))
        let json = #"""
        {"settings":[
         {"env":"DM_FULLSCREEN","label":"Display mode","kind":"choice","default":"0","options":[["0","Window"],["1","Fullscreen"]],"note":""},
         {"env":"DM_AUDIO_MUTE","label":"Mute sound","kind":"toggle","default":"0","note":"","level":"basic"},
         {"env":"DM_FPS_TARGET","label":"Frame rate","kind":"choice","default":"60","options":[["30","30 fps"],["60","60 fps"]],"note":""},
         {"env":"DM_OPMODE","label":"Console mode","kind":"choice","default":"1","options":[["0","Handheld"],["1","Docked"]],"note":""},
         {"env":"DM_RENDER_SCALE","label":"Render scale","kind":"range","default":"1","min":0.5,"max":1,"step":0.05,
          "base":{"docked":[1600,900],"handheld":[1280,720]},"note":""}
        ]}
        """#
        try Data(json.utf8).write(to: dm.appendingPathComponent("launcher.json"))
        let game = LibraryGame(titleID: titleID, name: "Sample Adventure", appPath: app.path)
        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.folders = [root.path]
        XCTAssertTrue(library.upsert(game))
        return (library, game)
    }

    func testPreviewAndDiscardLeaveLegacyAndPersonalDefaultsAndCalibrationUntouched() throws {
        let (library, original) = try fixture()
        var game = original
        game.launchOptions = ["DM_FPS_TARGET": "30", "DM_PAD_MAP": "A=B", "DM_SAVED_CHOICES": "0"]
        let store = SavedChoices(domain: domain)
        CFPreferencesSetAppValue("controller.Example" as CFString, "calibration" as CFString, domain as CFString)
        PersonalDefaults(values: ["DM_FULLSCREEN": "1"]).save(testDefaults)
        XCTAssertTrue(library.upsert(game))
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let initial = LaunchSelection(game: game, rows: rows, personal: .load(testDefaults))
        var draft = LaunchDraft()
        draft.stage(.docked, rows: rows, from: initial)
        draft.useForNew = true
        draft.mods = ["Temporary"]
        draft.recording = true
        let selection = draft.applying(to: initial, rows: rows)
        let result = GameStart.resolve(selection, settings: rows, library: library, controls: nil, labels: { $0 }, defaults: testDefaults)
        XCTAssertEqual(result.values["DM_FULLSCREEN"], .init(selected: "1", effective: "0", source: .disabled))
        XCTAssertEqual(result.values["DM_FPS_TARGET"]?.selected, "60")
        XCTAssertNil(store.raw("DM_FPS_TARGET"))
        XCTAssertNil(store.raw("DM_FULLSCREEN"))
        XCTAssertEqual(library.games[0], game)
        XCTAssertNil(testDefaults.object(forKey: FrameTimes.defaultsKey(titleID: titleID)))
        XCTAssertEqual(CFPreferencesCopyAppValue("controller.Example" as CFString, domain as CFString) as? String, "calibration")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("save").path))
    }

    func testPresetApplyAndRestoreOnlyTouchOfferedChoices() throws {
        let (library, original) = try fixture()
        var game = original
        game.launchOptions["DM_PAD_MAP"] = "A=B"
        XCTAssertTrue(library.upsert(game))
        let store = SavedChoices(domain: domain)
        CFPreferencesSetAppValue("controller.Example" as CFString, "calibration" as CFString, domain as CFString)
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let initial = LaunchSelection(game: game, rows: rows, personal: .init())
        var draft = LaunchDraft()
        draft.stage(.handheld, rows: rows.filter { $0.env != "DM_FPS_TARGET" }, from: initial)
        XCTAssertFalse(draft.pending)
        draft.stage(.handheld, rows: rows, from: initial)
        XCTAssertEqual(draft.edits, ["DM_OPMODE": "0", "DM_FPS_TARGET": "30"])
        let selection = draft.applying(to: initial, rows: rows)
        XCTAssertEqual(selection.sources["DM_OPMODE"], .preset)
        draft.mods = ["Example"]
        draft.recording = true
        XCTAssertTrue(draft.apply(to: library, initial: initial, rows: rows))
        XCTAssertEqual(store.raw("DM_FPS_TARGET") as? String, "30")
        XCTAssertEqual(store.raw("DM_OPMODE") as? String, "0")
        XCTAssertTrue(testDefaults.bool(forKey: FrameTimes.defaultsKey(titleID: titleID)))
        XCTAssertEqual(library.games[0].mods, ["Example"])
        let applied = LaunchSelection(game: library.games[0], rows: rows, personal: .init())
        var reset = LaunchDraft()
        reset.restore(rows, from: applied)
        XCTAssertEqual(store.raw("DM_FPS_TARGET") as? String, "30")
        XCTAssertTrue(reset.apply(to: library, initial: applied, rows: rows))
        XCTAssertNil(store.raw("DM_FPS_TARGET"))
        XCTAssertNil(store.raw("DM_OPMODE"))
        XCTAssertEqual(library.games[0].launchOptions["DM_PAD_MAP"], "A=B")
        XCTAssertEqual(CFPreferencesCopyAppValue("controller.Example" as CFString, domain as CFString) as? String, "calibration")
    }

    func testFailedLibraryWriteRollsBackAllGamePreferences() throws {
        let (_, game) = try fixture()
        let library = GameLibrary(file: dm.appendingPathComponent("launcher.json/blocked"), defaults: testDefaults)
        library.games = [game]
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let initial = LaunchSelection(game: game, rows: rows, personal: .init())
        var draft = LaunchDraft()
        draft.stage(.handheld, rows: rows, from: initial)
        draft.mods = ["Example"]
        draft.recording = true
        XCTAssertFalse(draft.apply(to: library, initial: initial, rows: rows))
        XCTAssertNil(SavedChoices(domain: domain).raw("DM_FPS_TARGET"))
        XCTAssertNil(SavedChoices(domain: domain).raw("DM_OPMODE"))
        XCTAssertNil(testDefaults.object(forKey: FrameTimes.defaultsKey(titleID: titleID)))
        XCTAssertEqual(library.games, [game])
    }

    func testDesktopAndConsoleAgreeWithPlayAndEnvironmentFiles() throws {
        let (library, game) = try fixture()
        let controls = ControlLayout(defaults: testDefaults)
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let store = SavedChoices(domain: domain)
        store.set(try XCTUnwrap(rows.first { $0.env == "DM_FPS_TARGET" }), "30")
        try Data("DM_FULLSCREEN=0\nDM_FPS_TARGET=60\nDM_FPS_TARGET=30\n".utf8).write(to: dm.appendingPathComponent("env.txt"))
        for console in [false, true] {
            let before = LaunchSelection(game: library.games[0], rows: rows, personal: .init())
            let preview = GameStart.resolve(before, settings: rows, library: library, controls: controls, labels: { $0 },
                                            fullscreen: console, homeMenu: console, defaults: testDefaults)
            let actual = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: { $0 },
                                               fullscreen: console, homeMenu: console, defaults: testDefaults)
            XCTAssertEqual(preview.environment, actual)
            XCTAssertNil(actual["DM_FPS_TARGET"])
            XCTAssertEqual(preview.values["DM_FPS_TARGET"], .init(selected: "30", effective: "60", source: .appFile))
            XCTAssertEqual(preview.values["DM_FULLSCREEN"]?.source, console ? .console : .appFile)
            XCTAssertEqual(preview.values["DM_FULLSCREEN"]?.effective, console ? "1" : "0")
        }
        let player = game.controllerEnvFiles(support: root).player
        try FileManager.default.createDirectory(at: player.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# ignored\n DM_FPS_TARGET =30 \nDM_FPS_TARGET=60\n".utf8).write(to: player)
        let current = LaunchSelection(game: game, rows: rows, personal: .init())
        let preview = GameStart.resolve(current, settings: rows, library: library, controls: controls, labels: { $0 }, support: root)
        XCTAssertEqual(preview.values["DM_FPS_TARGET"], .init(selected: "30", effective: "30", source: .playerFile))
    }

    func testSharedMapPreviewDoesNotImportAndKeyboardResetRestoresGlobalChoice() throws {
        let (library, game) = try fixture()
        let plist = app.appendingPathComponent("Contents/Info.plist")
        var info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        info["DMControllerMappings"] = 1
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        let list = dm.appendingPathComponent("launcher.json")
        let json = try String(contentsOf: list, encoding: .utf8)
        let keyboard = #"{"env":"DM_KBD_PLAYER","label":"Keyboard","kind":"choice","default":"default","options":[["default","Shared"],["separate","Separate"],["each","Each"]],"note":""},"#
        try Data(json.replacingOccurrences(of: #""settings":["#, with: #""settings":["# + keyboard).utf8).write(to: list)
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let row = try XCTUnwrap(rows.first { $0.env == "DM_KBD_PLAYER" })
        let store = SavedChoices(domain: domain)
        store.set(row, "separate")
        let controls = ControlLayout(defaults: testDefaults)
        controls.keyboardPlayerMode = .perKeyboard
        controls.setSends("A", "B")
        let sticks = StickDeadzoneSettings(custom: true, left: 19, right: 25)
        let initial = LaunchSelection(game: game, rows: rows, personal: .init())
        var draft = LaunchDraft()
        draft.set(row, row.def, from: initial)
        let preview = GameStart.resolve(draft.applying(to: initial, rows: rows), settings: rows, library: library,
                                        controls: controls, labels: { $0 }, sticks: sticks, defaults: testDefaults)
        let marker = ControllerPreferences.importedKey as CFString
        XCTAssertNil(CFPreferencesCopyAppValue(marker, domain as CFString))
        XCTAssertNil(store.raw("DM_PAD_MAP"))
        XCTAssertNil(preview.environment["DM_PAD_MAP"])
        XCTAssertEqual(preview.values[row.env], .init(selected: "default", effective: "each", source: .launcher))
        XCTAssertTrue(draft.apply(to: library, initial: initial, rows: rows))
        let actual = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: { $0 },
                                           sticks: sticks, defaults: testDefaults)
        XCTAssertNotNil(CFPreferencesCopyAppValue(marker, domain as CFString))
        XCTAssertEqual(actual, preview.environment)
        XCTAssertEqual(actual["DM_STICK_DEADZONE_L"], sticks.environment["DM_STICK_DEADZONE_L"])
    }

    func testOlderBuildRequiresLaunchEnvironmentAndHasNoPrewarmCommand() throws {
        let (library, game) = try fixture(modern: false, capable: false)
        let controls = ControlLayout(defaults: testDefaults)
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        SavedChoices(domain: domain).set(try XCTUnwrap(rows.first { $0.env == "DM_FPS_TARGET" }), "30")
        try Data("DM_FPS_TARGET=60\n".utf8).write(to: dm.appendingPathComponent("env.txt"))
        let selection = LaunchSelection(game: game, rows: rows, personal: .init())
        let result = GameStart.resolve(selection, settings: rows, library: library, controls: controls, labels: { $0 })
        XCTAssertEqual(result.values["DM_FPS_TARGET"], .init(selected: "30", effective: "30", source: .saved))
        let actual = GameStart.environment(for: game, library: library, controls: controls, repo: "", labels: { $0 })
        XCTAssertEqual(result.environment, actual)
        XCTAssertEqual(actual["DM_FPS_TARGET"], "30")
        XCTAssertNil(PrewarmList(app: app, save: root))
    }

    func testReadySnapshotRejectsChangesAndReportDoesNotExportPrivateData() throws {
        let (library, game) = try fixture()
        let stores = LauncherStores(defaults: testDefaults)
        stores.localizer.lang = .en
        stores.saveSettings.setGame(titleID, .init(saveFolder: root.appendingPathComponent("secret/save").path))
        let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: { $0 }))
        let overrides = dm.appendingPathComponent("env.txt")
        try Data("DM_FPS_TARGET=/private/secrets\nDM_KEYMAP=key\nDM_NICK=secret\n".utf8).write(to: overrides)
        func review() throws -> LaunchReview {
            let selection = LaunchSelection(game: game, rows: rows, personal: .init())
            return try XCTUnwrap(LaunchReview(selection: selection, rows: rows, library: library, controls: nil,
                                               sticks: nil, loc: stores.localizer, saves: stores.saveSettings, player: 1))
        }
        let first = try review()
        XCTAssertNotNil(first.prewarm)
        XCTAssertTrue(first.matches(try review()))
        let report = first.report(recorded: nil, outcome: .reused(7), t: stores.localizer.t)
        XCTAssertTrue(report.contains("NX2Apple " + AppUpdateStore.appVersion))
        XCTAssertTrue(report.contains("abcdef123456"))
        XCTAssertTrue(report.contains("123456abcdef"))
        XCTAssertTrue(report.contains("DM_FULLSCREEN"))
        for text in ["/", "secret", "key", "DM_NICK", "DM_FPS_TARGET", domain, "Sample Adventure"] {
            XCTAssertFalse(report.contains(text), text)
        }
        try Data("DM_FPS_TARGET=30\n".utf8).write(to: overrides)
        XCTAssertFalse(first.matches(try review()))
        let second = try review()
        SavedChoices(domain: domain).set(try XCTUnwrap(rows.first { $0.env == "DM_FPS_TARGET" }), "30")
        XCTAssertFalse(second.matches(try review()), "Even a choice hidden by a file override must invalidate readiness")
        let third = try review()
        try Data().write(to: dm.appendingPathComponent("programs.tsv"))
        XCTAssertFalse(third.matches(try review()))
        XCTAssertNil(try review().prewarm)
    }

    func testFastCachedLaunchRequiresAnotherCheckIfOptionsChangeAtReady() throws {
        let (library, game) = try fixture()
        let command = app.appendingPathComponent("Contents/MacOS/nxnative")
        let script = #"""
        #!/bin/sh
        test "$1" = "--update-prewarm" || exit 1
        echo checked >> "$0.checks"
        echo '{"result":"up_to_date","pipelines":42}'
        """#
        try Data(script.utf8).write(to: command, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let stores = LauncherStores(defaults: testDefaults)
        stores.saveSettings.setGame(titleID, .init(saveFolder: root.appendingPathComponent("save").path))
        let focus = PadFocus()
        focus.scope = "launch"
        var launches: [LaunchReview] = []
        let input = LaunchReadyInput(active: { true })
        let view = LaunchOptionsView(m: stores.build, library: library, gameID: game.id,
                                     playPrepared: { _, plan in launches.append(plan) }, input: input)
        let window = OffscreenWindow(size: NSSize(width: LauncherSheet.width, height: 800))
        window.contentView = NSHostingView(rootView: view.environmentObject(focus).environmentObject(stores.localizer)
            .environmentObject(stores.saveSettings).environmentObject(stores.players).launcherDropdownHost())
        window.orderFront(nil)
        defer { input.stop(); window.contentView = nil; window.orderOut(nil); window.close() }
        func waitFor(_ condition: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(5)
            while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            return condition()
        }
        func activate(_ target: String) throws {
            _ = try XCTUnwrap(waitFor({ focus.frame(of: target) != nil }) ? target : nil, "Missing \(target)")
            focus.focused = target
            focus.activate()
        }
        try activate("opt.review")
        try activate("review.primary")
        XCTAssertTrue(waitFor { focus.frame(of: "review.continue") != nil })
        XCTAssertTrue(launches.isEmpty)
        try Data("DM_FPS_TARGET=30\n".utf8).write(to: dm.appendingPathComponent("env.txt"))
        try activate("review.continue")
        try activate("review.primary")
        XCTAssertTrue(waitFor { focus.frame(of: "review.continue") != nil })
        XCTAssertTrue(launches.isEmpty)
        try activate("review.continue")
        XCTAssertTrue(waitFor { launches.count == 1 })
        XCTAssertEqual(launches.first?.resolution.values["DM_FPS_TARGET"]?.effective, "30")
        XCTAssertEqual(try String(contentsOf: command.appendingPathExtension("checks"), encoding: .utf8), "checked\nchecked\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("save").path))
    }

    func testCaptureOptions() throws {
        guard let directory = ProcessInfo.processInfo.environment["NX_LAUNCHER_CAPTURE_DIR"] else { throw XCTSkip("Visual QA") }
        let (library, game) = try fixture()
        try Data("DM_FPS_TARGET=30\n".utf8).write(to: dm.appendingPathComponent("env.txt"))
        let stores = LauncherStores(defaults: testDefaults)
        stores.saveSettings.setGlobal(.init(saveRoot: "/Volumes/Example"))
        NSApplication.shared.setActivationPolicy(.accessory)
        func capture(_ name: String, _ view: some View) throws {
            let size = NSSize(width: LauncherSheet.width, height: 920)
            let host = NSHostingView(rootView: view.environment(\.dsSheetMaxHeight, size.height)
                .environmentObject(PadFocus()).environmentObject(stores.localizer)
                .environmentObject(stores.saveSettings).environmentObject(stores.players)
                .launcherDropdownHost().frame(width: size.width, height: size.height))
            let window = OffscreenWindow(size: size, styleMask: [.borderless])
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(stores.localizer.lang.code).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        }
        try Data("C\tfixture\nR\tfixture\nR\tfixture2\n".utf8).write(to: root.appendingPathComponent("pso_user.tsv"))
        for lang in Lang.all {
            stores.saveSettings.setGame(titleID, .init(saveFolder: root.appendingPathComponent("save").path))
            stores.localizer.lang = lang
            let rows = try XCTUnwrap(game.desktopSettings(repo: "", labels: stores.localizer.t))
            let initial = LaunchSelection(game: game, rows: rows, personal: .init())
            for state in ["changes", "review", "preparing", "ready"] {
                var draft = LaunchDraft()
                if state == "changes" { draft.stage(.handheld, rows: rows, from: initial) }
                let selection = draft.applying(to: initial, rows: rows)
                let plan = try XCTUnwrap(LaunchReview(selection: selection, rows: rows, library: library, controls: nil,
                                                     sticks: nil, loc: stores.localizer, saves: stores.saveSettings, player: 1))
                try capture(state, LaunchOptionsView(m: stores.build, library: library, gameID: game.id,
                    playPrepared: { _, _ in }, initial: initial, draft: draft, review: plan, outcome: state == "ready" ? .reused(42) : nil,
                    preparationID: state == "preparing" ? UUID() : nil, showProgress: state == "preparing"))
            }
            stores.saveSettings.setGame(titleID, .init())
            for category in LaunchCategory.allCases {
                try capture(category.rawValue, LaunchOptionsView(m: stores.build, library: library, gameID: game.id, initialCategory: category, savesListDevices: { [] }))
            }
        }
    }
}
