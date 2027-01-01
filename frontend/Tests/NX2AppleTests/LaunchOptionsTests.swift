import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXModel
@testable import NXLauncher

/// Launch options beyond the app's own list: Display mode, the basic / advanced split, the render scale in pixels, and mods.
final class LaunchOptionsTests: IsolatedDefaultsTestCase {
    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("nxnative-launch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temporary) }

    /// A Mac app with a launcher.json of the given rows, and a repository with a profile for its title ID.
    private func app(_ rows: String, renderBase: String? = nil) throws -> (app: String, repo: String) {
        let app = temporary.appendingPathComponent("Game.app")
        let dm = app.appendingPathComponent("Contents/Resources/dm")
        try FileManager.default.createDirectory(at: dm, withIntermediateDirectories: true)
        try #"{"game": "01007EF00011E000", "settings": [\#(rows)]}"#.write(to: dm.appendingPathComponent("launcher.json"), atomically: true, encoding: .utf8)
        let profile = temporary.appendingPathComponent("repo/dm/games/01007EF00011E000")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try "title_id\t01007EF00011E000\n\(renderBase.map { "render_base\t\($0)\n" } ?? "")".write(to: profile.appendingPathComponent("game.tsv"), atomically: true, encoding: .utf8)
        return (app.path, temporary.appendingPathComponent("repo").path)
    }

    private let scale = #"{"env": "DM_RENDER_SCALE", "kind": "range", "label": "Render scale", "note": "", "default": "1.0", "section": "Game", "min": 0.5, "max": 1.0, "step": 0.05}"#
    private let opmode = #"{"env": "DM_OPMODE", "kind": "choice", "label": "Console mode", "note": "", "default": "1", "section": "Game", "options": [["1", "Docked"], ["0", "Handheld"]]}"#
    private let hud = #"{"env": "DM_METAL_HUD", "kind": "toggle", "label": "Metal HUD", "note": "", "default": "0", "section": "Performance", "on": "1", "off": "0"}"#

    func testTheBuildsEnglishRowsAreShownInTheLaunchersLanguage() throws {
        let unknown = #"{"env": "DM_NEW", "kind": "choice", "label": "New setting", "note": "A note", "default": "a", "section": "Game", "options": [["a", "Alpha"]]}"#
        let (app, repo) = try app([opmode, unknown].joined(separator: ","))
        let sv = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .sv) }))
        let mode = try XCTUnwrap(sv.first { $0.env == "DM_OPMODE" })
        XCTAssertEqual(mode.label, "Konsolläge")
        XCTAssertEqual(mode.options ?? [], [["1", "Dockad"], ["0", "Handhållen"]], "the values stay, the labels change")
        let new = try XCTUnwrap(sv.first { $0.env == "DM_NEW" })
        XCTAssertEqual([new.label, new.note], ["New setting", "A note"], "a row the table does not know keeps the build's text")
        XCTAssertEqual(new.options ?? [], [["a", "Alpha"]])
        let zh = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .zh) }))
        XCTAssertEqual(zh.first { $0.env == "DM_OPMODE" }?.label, "主机模式")
    }

    /// A choice whose values have their own notes (launch.opt.<VAR>.<value>.note) carries them in the launcher's language, so the row
    /// shows the chosen value's note. A choice without them keeps the setting's note only.
    func testAChoiceCarriesTheNotesOfItsValues() throws {
        let keyboard = #"{"env": "DM_KBD_PLAYER", "kind": "choice", "label": "Keyboard mode", "note": "One note for all", "default": "default", "section": "Controls", "options": [["default", "Shared"], ["separate", "Separate"], ["each", "Per keyboard"]]}"#
        let (app, repo) = try app([opmode, keyboard].joined(separator: ","))
        let zh = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .zh) }))
        let row = try XCTUnwrap(zh.first { $0.env == "DM_KBD_PLAYER" })
        XCTAssertEqual(row.options?.map { $0[1] }, ["合用", "独立", "多键盘"])
        XCTAssertEqual(Set(row.optionNotes.keys), ["default", "separate", "each"])
        XCTAssertEqual(row.optionNotes["separate"], L10n.string("launch.opt.DM_KBD_PLAYER.separate.note", .zh))
        let en = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .en) }))
        XCTAssertEqual(en.first { $0.env == "DM_KBD_PLAYER" }?.optionNotes["each"], L10n.string("launch.opt.DM_KBD_PLAYER.each.note", .en))
        XCTAssertEqual(zh.first { $0.env == "DM_OPMODE" }?.optionNotes, [:], "a choice without value notes shows the setting's note")
    }

    /// Every row of dm/games/settings.tsv and every language of dm/tools/nacp.py has its launch.set or launch.opt entry, with the same
    /// English, so a row added there is translated here too.
    func testEveryPlayerFacingSettingHasItsEntries() throws {
        let tsv = try String(contentsOf: BuildFailureTests.engine.appendingPathComponent("dm/games/settings.tsv"), encoding: .utf8)
        for line in tsv.split(separator: "\n") where !line.hasPrefix("#") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count > 6 else { continue }
            XCTAssertEqual(L10n.string("launch.set." + c[0], .en), c[6], c[0])
            // Upstream notes with semicolons are rephrased without semicolons in launch.set.*; ios.setting.* keeps the verbatim lookup key.
            let semicolonNotes: Set<String> = ["DM_PSO_MTL4", "DM_FRAMEGEN", "DM_VIEWPORT_X", "DM_VIEWPORT_Y", "DM_KBD_PLAYER"]
            if c.count > 7, !c[7].isEmpty, !semicolonNotes.contains(c[0]) { XCTAssertEqual(L10n.string("launch.set.\(c[0]).note", .en), c[7], c[0]) }
            if c[1] == "choice", c[2] != "languages" {
                for pair in c[2].split(separator: ",") {   // an option only some games have carries ?<condition> after its label
                    let v = pair.split(separator: "?", maxSplits: 1)[0].split(separator: "=", maxSplits: 1).map(String.init)
                    XCTAssertEqual(L10n.string("launch.opt.\(c[0]).\(v[0])", .en), v[1], c[0])
                }
            }
        }
        let nacp = try String(contentsOf: BuildFailureTests.engine.appendingPathComponent("dm/tools/nacp.py"), encoding: .utf8)
        let re = try NSRegularExpression(pattern: #"\('([A-Za-z-0-9]+)', '([^']+)'\)"#)
        let langs = re.matches(in: nacp, range: NSRange(nacp.startIndex..., in: nacp)).map { m in
            (String(nacp[Range(m.range(at: 1), in: nacp)!]), String(nacp[Range(m.range(at: 2), in: nacp)!]))
        }
        XCTAssertEqual(langs.count, 18)
        for (code, name) in langs { XCTAssertEqual(L10n.string("launch.opt.DM_LANG." + code, .en), name, code) }
    }

    func testDisplayModeComesAfterTheRenderScaleAndWindowLeavesTheVariableUnset() throws {
        let (app, repo) = try app([scale, opmode].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { $0 }))
        XCTAssertEqual(list.map(\.env), ["DM_RENDER_SCALE", "DM_FULLSCREEN", "DM_OPMODE"])
        var game = LibraryGame(titleID: "01007EF00011E000", name: "Zelda")
        XCTAssertNil(game.launchEnvironment(list)["DM_FULLSCREEN"], "the host starts fullscreen when the variable is set at all")
        game.launchOptions["DM_FULLSCREEN"] = "1"
        XCTAssertEqual(game.launchEnvironment(list)["DM_FULLSCREEN"], "1")
    }

    func testBasicRowsFirstTheRestAdvancedUnlessTheListSaysOtherwise() throws {
        let leveled = #"{"env": "DM_METAL_HUD", "kind": "toggle", "label": "Metal HUD", "note": "", "default": "0", "section": "Performance", "on": "1", "off": "0", "level": "basic"}"#
        let (app, repo) = try app([scale, hud].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { $0 }))
        XCTAssertEqual(list.filter(\.isBasic).map(\.env), ["DM_RENDER_SCALE", "DM_FULLSCREEN"])
        XCTAssertEqual(list.filter { !$0.isBasic }.map(\.env), ["DM_METAL_HUD"])
        let (app2, _) = try self.app(leveled)
        XCTAssertTrue(try XCTUnwrap(LaunchSetting.read(app: app2)).first!.isBasic, "a level in launcher.json wins over the default split")
    }

    func testRenderScaleInPixelsFromTheProfile() throws {
        let (app, repo) = try app(scale, renderBase: "1600x900 1280x720")
        let s = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { $0 })?.first)
        XCTAssertEqual(s.pixels(scale: 0.5, docked: true), "800×450")
        XCTAssertEqual(s.pixels(scale: 0.75, docked: false), "960×540")
        let (plain, repo2) = try self.app(scale)
        XCTAssertNil(try XCTUnwrap(LaunchSetting.forMac(app: plain, titleID: "01007EF00011E000", repo: repo2, labels: { $0 })?.first).pixels(scale: 1, docked: true),
                     "without render_base the row stays in percent")
    }

    func testRenderScaleWithBaseCapDecodesAndClampsPixels() throws {
        let pokopiaScale = #"{"env": "DM_RENDER_SCALE", "kind": "range", "label": "Render scale", "note": "", "default": "1.0", "section": "Game", "level": "basic", "min": 0.5, "max": 1.0, "step": 0.05, "base": {"docked": [1920, 1080], "handheld": [1920, 1080], "cap": {"docked": [1920, 1080], "handheld": [1600, 900]}}}"#
        let (app, repo) = try self.app([pokopiaScale, opmode].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "0400A3A01EE4C000", repo: repo, labels: { $0 }))
        let row = try XCTUnwrap(list.first { $0.env == "DM_RENDER_SCALE" }, "base.cap must not cause Lossy decoding to drop DM_RENDER_SCALE")
        XCTAssertEqual(row.pixels(scale: 0.5, docked: false), "960×540")
        XCTAssertEqual(row.pixels(scale: 0.75, docked: false), "1440×810")
        XCTAssertEqual(row.pixels(scale: 0.9, docked: false), "1600×900", "handheld clamps to render_cap 1600x900")
        XCTAssertEqual(row.pixels(scale: 1.0, docked: false), "1600×900")
        XCTAssertEqual(row.pixels(scale: 1.0, docked: true), "1920×1080", "docked reaches full 1920x1080")

        // Fallback from game.tsv also parses render_cap beside render_base
        let profile = temporary.appendingPathComponent("repo/dm/games/0400A3A01EE4C000")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try "title_id\t0400A3A01EE4C000\nrender_base\t1920x1080 1920x1080\nrender_cap\t1920x1080 1600x900\n"
            .write(to: profile.appendingPathComponent("game.tsv"), atomically: true, encoding: .utf8)
        let (fallbackApp, _) = try self.app(scale)
        let fallback = try XCTUnwrap(LaunchSetting.forMac(app: fallbackApp, titleID: "0400A3A01EE4C000", repo: repo, labels: { $0 })?.first { $0.env == "DM_RENDER_SCALE" })
        XCTAssertEqual(fallback.pixels(scale: 1.0, docked: false), "1600×900")
        XCTAssertEqual(fallback.pixels(scale: 1.0, docked: true), "1920×1080")
    }

    func testRecipeIsNeverTheOverlayEvenWhenPreviouslyEnabled() throws {
        var game = LibraryGame(titleID: "0400486024DEC000", name: "Sample")
        game.mods = ["oot-hr"]
        let mods = GameMod.folder(for: game, library: temporary.path)
        let mod = mods.appendingPathComponent("oot-hr")
        try FileManager.default.createDirectory(at: mod, withIntermediateDirectories: true)
        let manifest = mod.appendingPathComponent("nx2apple-mod.json")
        // Even a broken recipe must not fall through to the loose overlay layout.
        try Data("{".utf8).write(to: manifest)
        try Data("raise SystemExit(1)".utf8).write(to: mod.appendingPathComponent("build.py"))
        func scan() -> [GameMod] { GameMod.list(in: mods, titleID: game.titleID) }
        XCTAssertEqual(scan().map(\.usable), [false])
        XCTAssertEqual(scan().first?.recipeFolder?.path, mod.path)
        XCTAssertEqual(game.modEnvironment(scan()), [:])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mod.path).sorted(), ["build.py", "nx2apple-mod.json"])
        let output = mod.appendingPathComponent("romfs")
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: temporary)
        XCTAssertFalse(try XCTUnwrap(scan().first).usable)
        try FileManager.default.removeItem(at: output)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try Data([1]).write(to: output.appendingPathComponent("file"))
        XCTAssertEqual(game.modEnvironment(scan()), ["DM_ROMFS_OVERLAY": output.path])
    }

    func testModsAreFoundInTheirLayoutsAndPassedInListOrder() throws {
        var game = LibraryGame(titleID: "01007EF00011E000", name: "Zelda")
        let folder = GameMod.folder(for: game, library: temporary.path)
        let fm = FileManager.default
        for path in ["B Plain/Actor/x.bin", "A Romfs/romfs/Actor/y.bin", "C Atmosphere/atmosphere/contents/01007EF00011E000/romfs/z.bin", "D Code/exefs/main.npdm"] {
            let file = folder.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        let mods = GameMod.list(in: folder, titleID: game.titleID)
        XCTAssertEqual(mods.map(\.name), ["A Romfs", "B Plain", "C Atmosphere", "D Code"])
        XCTAssertEqual(mods.map(\.usable), [true, true, true, false])
        XCTAssertEqual(game.modEnvironment(mods), [:])
        game.mods = ["C Atmosphere", "D Code", "A Romfs"]
        XCTAssertEqual(game.modEnvironment(mods)["DM_ROMFS_OVERLAY"],
                       [folder.appendingPathComponent("A Romfs/romfs").path,
                        folder.appendingPathComponent("C Atmosphere/atmosphere/contents/01007EF00011E000/romfs").path].joined(separator: ":"),
                       "the list's order (higher wins), and a code-only mod left out")
    }

    func testShortChoicesAreSegmentedAndTheGameLanguageIsAlwaysAMenu() {
        func segmented(_ env: String, _ labels: [String]) -> Bool { LaunchControl.isSegmented(env: env, labels: labels) }
        XCTAssertTrue(segmented("DM_FPS_TARGET", ["30 fps", "60 fps"]))
        XCTAssertTrue(segmented("DM_OPMODE", ["Docked", "Handheld"]))
        XCTAssertTrue(segmented("DM_FULLSCREEN", ["Window", "Fullscreen"]))
        XCTAssertTrue(segmented("DM_PRESENT_UPSCALE", ["Standard", "MetalFX"]))
        XCTAssertTrue(segmented("DM_FULLSCREEN", ["Fenster", "Vollbild"]))
        XCTAssertTrue(segmented("DM_FULLSCREEN", ["窗口", "全屏"]))
        XCTAssertFalse(segmented("DM_LANG", ["English", "Japanese"]), "the game language is a menu, as on the iPhone")
        XCTAssertFalse(segmented("DM_LANG", ["en", "ja", "de"]))
        XCTAssertFalse(segmented("DM_X", ["American English", "Japanese"]), "a label that does not fit its segment")
        XCTAssertFalse(segmented("DM_X", ["One", "Two", "Seven tens"]), "three segments are narrower than two")
        XCTAssertFalse(segmented("DM_X", ["A", "B", "C", "D"]), "four or more are a menu")
    }

    /// #574: a list without a render scale row says so above the settings, and names the rows that come closest, by the sheet's labels.
    func testAListWithoutARenderScaleSaysWhyAndNamesTheClosestRows() throws {
        let upscale = #"{"env": "DM_PRESENT_UPSCALE", "kind": "choice", "label": "Upscaling", "note": "", "default": "off", "section": "Game", "options": [["off", "Standard"], ["metalfx", "MetalFX"]]}"#
        func note(_ rows: [String], _ lang: Lang = .en) throws -> ResolutionNote.Text? {
            let (app, repo) = try self.app(rows.joined(separator: ","))
            let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, lang) }))
            return ResolutionNote.text(list, t: { L10n.string($0, lang) })
        }
        XCTAssertEqual(try note([opmode, upscale, hud]),
                       ResolutionNote.Text(title: "This game has no resolution setting yet.",
                                           detail: "The closest settings are Console mode and Upscaling (under Advanced settings)."),
                       "Xenoblade Chronicles 2's list: Console mode is basic, Upscaling sits under Advanced settings")
        XCTAssertEqual(try note([opmode, upscale], .zh)?.detail, "最接近的设置是主机模式和超分（在高级设置中）。")
        XCTAssertEqual(try note([upscale])?.detail, "The closest setting is Upscaling (under Advanced settings).")
        XCTAssertEqual(try note([hud]), ResolutionNote.Text(title: "This game has no resolution setting yet.", detail: nil))
        XCTAssertNil(try note([scale, opmode, upscale]), "a game with a render scale row has its resolution setting")
        XCTAssertEqual(try note([]), ResolutionNote.Text(title: "This game has no resolution setting yet.", detail: nil),
                       "a build with no rows of its own still has Display mode, and no render scale")
        XCTAssertNil(ResolutionNote.text([], t: { L10n.string($0, .en) }), "no rows at all: the sheet says launch.none instead")
        let (app, repo) = try self.app([opmode, upscale].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .en) }))
        XCTAssertEqual(ResolutionNote.text(list, shown: { $0.env != "DM_PRESENT_UPSCALE" }, t: { L10n.string($0, .en) })?.detail,
                       "The closest setting is Console mode.", "a row the sheet hides (a sub-setting whose parent is off) is not named")
    }

    @MainActor func testFrameGenerationRowFollows30FpsAndRendersInEnglishAndChinese() throws {
        let fps = #"{"env": "DM_FPS_TARGET", "kind": "choice", "label": "Frame rate", "note": "", "default": "30", "section": "Game", "options": [["30", "30 fps"], ["60", "60 fps"]], "level": "basic"}"#
        let fg = #"{"env": "DM_FRAMEGEN", "kind": "toggle", "label": "Frame generation", "note": "Shows 60 frames a second while the game draws 30. MetalFX makes a frame between each two, with less work and heat than 60 fps, slightly more input delay, and possible smearing on fast motion.", "default": "0", "section": "Game", "on": "1", "off": "0", "needs": "DM_FPS_TARGET=30"}"#
        let (app, repo) = try self.app([fps, fg, scale, opmode].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .zh) }))
        let fgRow = try XCTUnwrap(list.first { $0.env == "DM_FRAMEGEN" })
        XCTAssertEqual(LaunchCategory.of(fgRow), .performance)
        XCTAssertEqual(fgRow.label, "帧生成")
        XCTAssertTrue(fgRow.isShown(in: list) { $0.env == "DM_FPS_TARGET" ? "30" : $0.def })
        XCTAssertFalse(fgRow.isShown(in: list) { $0.env == "DM_FPS_TARGET" ? "60" : $0.def })

        guard let captureDir = ProcessInfo.processInfo.environment["NX_FRAMEGEN_CAPTURE_DIR"] else { return }
        let outURL = URL(fileURLWithPath: captureDir)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let bundleURL = URL(fileURLWithPath: app)
        let macOS = bundleURL.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: macOS.appendingPathComponent("nxnative"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        try FileManager.default.createSymbolicLink(at: macOS.appendingPathComponent("dmhost"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let domain = TestPreferences.domain(in: temporary, "framegen")
        let plist: [String: Any] = ["DMTitleID": "01007EF00011E000", "CFBundleDisplayName": "The Legend of Zelda: Breath of the Wild",
                                    "CFBundleExecutable": "nxnative", "CFBundleIdentifier": domain]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        defer { CFPreferencesAppSynchronize(domain as CFString) }
        let game = LibraryGame(titleID: "01007EF00011E000", name: "The Legend of Zelda: Breath of the Wild", appPath: app)
        let fpsSetting = try XCTUnwrap(list.first(where: { $0.env == "DM_FPS_TARGET" }))
        let choices = SavedChoices(app: app, titleID: "01007EF00011E000")
        XCTAssertEqual(LaunchDestination(game), .mac)
        struct Snapshot: Codable { let games: [LibraryGame]; let folder: String }
        let libFile = temporary.appendingPathComponent("library.json")
        try JSONEncoder().encode(Snapshot(games: [game], folder: temporary.path)).write(to: libFile)
        let library = GameLibrary(file: libFile)
        let stores = LauncherStores(defaults: testDefaults)
        stores.repo.path = repo
        func snap(_ fileName: String, _ lang: Lang) throws {
            stores.build.lang = lang
            stores.localizer.lang = lang
            let view = LaunchOptionsView(m: stores.build, library: library, gameID: library.games[0].id,
                                         initialCategory: .performance, initialAdvancedOpen: true)
                .environmentObject(PadFocus())
                .environmentObject(stores.localizer)
                .environmentObject(stores.saveSettings)
                .environmentObject(stores.players)
                .environment(\.dsSheetMaxHeight, 1080)
                .launcherDropdownHost()
            let host = NSHostingView(rootView: view)
            let size = NSSize(width: LauncherSheet.width, height: 1040)
            let window = OffscreenWindow(size: size)
            window.contentView = host
            window.orderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: outURL.appendingPathComponent(fileName))
            window.orderOut(nil)
        }
        for lang in [Lang.en, Lang.zh] {
            choices.set(fpsSetting, "60")
            try snap("framegen-before-\(lang.code).png", lang)
            choices.set(fpsSetting, "30")
            try snap("framegen-after-\(lang.code).png", lang)
        }
    }

    @MainActor func testHiddenAdvancedSettingsDoNotRenderEmptyAdvancedCard() throws {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousAX = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previousAX ?? false, forAttribute: enhanced) }

        let fps = #"{"env": "DM_FPS_TARGET", "kind": "choice", "label": "Frame rate", "note": "", "default": "30", "section": "Game", "options": [["30", "30 fps"], ["60", "60 fps"]], "level": "basic"}"#
        let fg = #"{"env": "DM_FRAMEGEN", "kind": "toggle", "label": "Frame generation", "note": "", "default": "0", "section": "Game", "on": "1", "off": "0", "needs": "DM_FPS_TARGET=30"}"#
        let (app, repo) = try self.app([fps, fg, scale, opmode].joined(separator: ","))
        let list = try XCTUnwrap(LaunchSetting.forMac(app: app, titleID: "01007EF00011E000", repo: repo, labels: { L10n.string($0, .en) }))
        let fpsSetting = try XCTUnwrap(list.first { $0.env == "DM_FPS_TARGET" })
        NSApplication.shared.setActivationPolicy(.accessory)
        let bundleURL = URL(fileURLWithPath: app)
        let macOS = bundleURL.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: macOS.appendingPathComponent("nxnative"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        try FileManager.default.createSymbolicLink(at: macOS.appendingPathComponent("dmhost"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let domain = TestPreferences.domain(in: temporary, "hidden-adv")
        let plist: [String: Any] = ["DMTitleID": "01007EF00011E000", "CFBundleDisplayName": "Breath of the Wild",
                                    "CFBundleExecutable": "nxnative", "CFBundleIdentifier": domain]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        defer { CFPreferencesAppSynchronize(domain as CFString) }
        let game = LibraryGame(titleID: "01007EF00011E000", name: "Breath of the Wild", appPath: app)
        let choices = SavedChoices(app: app, titleID: "01007EF00011E000")
        struct Snapshot: Codable { let games: [LibraryGame]; let folder: String }
        let libFile = temporary.appendingPathComponent("library.json")
        try JSONEncoder().encode(Snapshot(games: [game], folder: temporary.path)).write(to: libFile)
        let library = GameLibrary(file: libFile)
        let stores = LauncherStores(defaults: testDefaults)
        stores.repo.path = repo
        stores.build.lang = .en
        stores.localizer.lang = .en

        func renderedTexts() -> [String] {
            let view = LaunchOptionsView(m: stores.build, library: library, gameID: library.games[0].id,
                                         initialCategory: .performance, initialAdvancedOpen: true)
                .environmentObject(PadFocus())
                .environmentObject(stores.localizer)
                .environmentObject(stores.saveSettings)
                .environmentObject(stores.players)
                .environment(\.dsSheetMaxHeight, 1080)
                .launcherDropdownHost()
            let host = NSHostingView(rootView: view)
            let window = OffscreenWindow(size: NSSize(width: LauncherSheet.width, height: 1040))
            window.contentView = host
            window.orderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            host.layoutSubtreeIfNeeded()
            var texts: [String] = []
            func walk(_ element: AnyObject) {
                if let label = element.accessibilityLabel?(), !label.isEmpty { texts.append(label) }
                if let title = element.accessibilityTitle?(), !title.isEmpty { texts.append(title) }
                if let value = element.accessibilityAttributeValue?(.value) as? String, !value.isEmpty { texts.append(value) }
                let children = (element.accessibilityChildren?() ?? []) as [AnyObject]
                for child in children { walk(child) }
            }
            walk(host)
            window.orderOut(nil)
            return texts
        }

        choices.set(fpsSetting, "60")
        let texts60 = renderedTexts()
        XCTAssertFalse(texts60.contains { $0.contains("Advanced settings") }, "hides Advanced card when all advanced rows are hidden by needs: \(texts60)")

        choices.set(fpsSetting, "30")
        let texts30 = renderedTexts()
        XCTAssertTrue(texts30.contains { $0.contains("Advanced settings") }, "shows Advanced card when advanced row becomes visible: \(texts30)")
        XCTAssertTrue(texts30.contains { $0.contains("Frame generation") }, "shows Frame generation row under 30 fps: \(texts30)")
    }
}
