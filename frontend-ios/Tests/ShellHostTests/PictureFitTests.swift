import Foundation
import Testing
import ShellUI
@testable import ShellHost

/// The Picture row of a game's settings (#545): Fit or Fill, per game, passed to the engine as DM_PICTURE_FIT.
/// The row is the one dm/games/settings.py writes into launcher.json for an iOS game (platform:ios).
@MainActor @Suite struct PictureFitTests {
    static let note = "Fill crops the game's 16:9 picture to cover the screen. Health bars, subtitles or maps near the edges can be cut off. A full-screen picture without cropping needs a patch for each game."
    static let row: [String: Any] = ["env": "DM_PICTURE_FIT", "kind": "choice", "section": "Game", "label": "Picture", "note": note,
                                     "default": "fit", "options": [["fit", "Fit"], ["fill", "Fill"]]]

    /// The orbit fixture with the Picture row after its Game rows, as the engine's list puts it.
    private func box() throws -> Sandbox {
        let box = try Sandbox()
        try box.giveAppData()
        let url = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var settings = try #require(json["settings"] as? [[String: Any]])
        settings.insert(Self.row, at: 1)
        json["settings"] = settings
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return box
    }

    private func pictureRow(_ model: ShellHostModel) throws -> SettingRow {
        let detail = try #require(model.details.first { $0.id == Fixtures.orbit })
        return try #require(detail.sections.first { $0.id == "Game" }?.rows.first { $0.id == "DM_PICTURE_FIT" })
    }

    @Test func theRowIsATwoWayChoiceWithItsNoteAndFitByDefault() throws {
        let box = try box()   // kept for the test: the sandbox removes its folder when it goes
        let model = ShellHostModel(config: box.config())
        let row = try pictureRow(model)
        #expect(row.value == "fit", "Fit is today's picture and stays the default")
        #expect(row.label == "Picture" && row.note == Self.note + " " + LauncherProfile.stretchNote)
        guard case .choice(let options) = row.kind else { Issue.record("not a choice"); return }
        #expect(options.map(\.id) == ["fit", "fill", "stretch"] && options.map(\.label) == ["Fit", "Fill", "Stretch"], "the shell adds Stretch")
        #expect(!row.note.contains(";"))
    }

    @Test func stretchIsAddedOnceAndPassedToTheEngine() async throws {
        let box = try box()
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        model.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "stretch")
        #expect(try pictureRow(model).value == "stretch")
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_PICTURE_FIT"] == "stretch")

        // An engine that already lists Stretch keeps its own row as it is.
        var row = Self.row
        row["options"] = [["fit", "Fit"], ["fill", "Fill"], ["stretch", "Stretch"]]
        let data = try JSONSerialization.data(withJSONObject: ["schema": 1, "game": Fixtures.orbit, "settings": [row]])
        let profile = try LauncherProfile.parse(data)
        #expect(profile.settings[0].options?.count == 3 && profile.settings[0].note == Self.note)
    }

    @Test func fillIsKeptPerGameAndPassedToTheEngine() async throws {
        let box = try box()
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_PICTURE_FIT"] == "fit")

        model.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "fill")
        #expect(box.defaults(Fixtures.orbit).string(forKey: "launcher.DM_PICTURE_FIT") == "fill", "in the game's own suite")
        #expect(try pictureRow(model).value == "fill")
        await model.playNow(Fixtures.orbit)
        let game = try #require(launcher.launched.last)
        #expect(game.environment["DM_PICTURE_FIT"] == "fill")
        let plan = EngineLaunchPlan.make(game: game, appResources: box.root, documents: box.root, envFileText: nil)
        #expect(plan.environment["DM_PICTURE_FIT"] == "fill", "setenv gets it before the engine reads it")

        // A new model over the same suite, as after a relaunch, still has Fill. Fit again stores nothing.
        let again = ShellHostModel(config: box.config(), launcher: launcher)
        #expect(try pictureRow(again).value == "fill")
        again.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "fit")
        #expect(box.defaults(Fixtures.orbit).object(forKey: "launcher.DM_PICTURE_FIT") == nil)
    }

    @Test func aValueTheEngineDoesNotReadIsRefused() throws {
        let box = try box()
        let profile = try LauncherProfile.parse(Data(contentsOf: box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")))
        let store = GameSettingsStore(profile: profile, defaults: box.defaults(Fixtures.orbit))
        #expect(!store.set("DM_PICTURE_FIT", to: "zoom"), "only Fit, Fill and the shell's Stretch")
        #expect(store.values()["DM_PICTURE_FIT"] == "fit")
    }

    @Test func portraitLaunchPreservesPerGameTouchSize() async throws {
        let box = try box()
        let url = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var settings = try #require(json["settings"] as? [[String: Any]])
        settings.append([
            "env": "DM_ROTATION",
            "kind": "choice",
            "section": "Game",
            "label": "Rotation",
            "note": "",
            "default": "auto",
            "options": [["auto", "Automatic"], ["landscape", "Landscape"], ["portrait", "Portrait"]]
        ])
        settings.append([
            "env": "DM_TOUCH_SIZE",
            "kind": "choice",
            "section": "Controls",
            "label": "Size",
            "note": "",
            "default": "medium",
            "options": [["small", "Small"], ["medium", "Medium"], ["large", "Large"]]
        ])
        json["settings"] = settings
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        model.shellSettings.storeTouchSize("small", for: .landscape)
        model.shellSettings.storeTouchSize("large", for: .portrait)
        model.change(Fixtures.orbit, setting: "DM_ROTATION", value: "portrait")
        model.change(Fixtures.orbit, setting: "DM_TOUCH_SIZE", value: "large")

        await model.playNow(Fixtures.orbit)
        let fitGame = try #require(launcher.launched.last)
        let fitPlan = EngineLaunchPlan.make(game: fitGame, appResources: box.root, documents: box.root, envFileText: nil)
        #expect(fitPlan.environment["DM_PICTURE_FIT"] == "fit")
        #expect(fitPlan.environment["DM_TOUCH_SIZE"] == "large")
        #expect(fitPlan.environment["DM_TOUCH_SIZE_PORTRAIT"] == nil)
    }

    @Test func stretchOptionAndNotesAreLocalized() throws {
        let box = try box()
        let data = try Data(contentsOf: box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json"))
        let profile = try LauncherProfile.parse(data)
        let pictureSetting = try #require(profile.settings.first { $0.env == "DM_PICTURE_FIT" })
        #expect(pictureSetting.options?.map { $0[0] } == ["fit", "fill", "stretch"])

        // Non-English ShellUI string catalog translates "Stretch", the combined Picture note, and standalone stretchNote
        let zhPath = try #require(ShellStrings.bundle.path(forResource: "zh-Hans", ofType: "lproj"))
        let zhBundle = try #require(Bundle(path: zhPath))
        #expect(ShellStrings.setting("Stretch", bundle: zhBundle) == "拉伸")
        let combined = Self.note + " " + LauncherProfile.stretchNote
        let localizedNote = ShellStrings.setting(combined, bundle: zhBundle)
        #expect(localizedNote != combined)
        #expect(localizedNote.contains("拉伸"))
        let localizedStretchOnly = ShellStrings.setting(LauncherProfile.stretchNote, bundle: zhBundle)
        #expect(localizedStretchOnly != LauncherProfile.stretchNote)
        #expect(localizedStretchOnly.contains("拉伸"))
        #expect(ShellStrings.setting("Picture", bundle: zhBundle) == "画面")
        #expect(ShellStrings.setting("Fit", bundle: zhBundle) == "适应")
    }

    @Test func missingPictureRowFromNewEngineIsSuppliedByShellWithFitAndStretch() async throws {
        // Newer upstream engines (since 82890e3a6) omit DM_PICTURE_FIT from launcher.json.
        // The shell must still offer Picture (Fit / Stretch) in the Game section and pass DM_PICTURE_FIT=stretch.
        let box = try Sandbox()
        try box.giveAppData()
        let url = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")
        let rawProfile = try LauncherProfile.parse(Data(contentsOf: url))
        #expect(!rawProfile.settings.contains { $0.env == "DM_PICTURE_FIT" }, "fixture mimics new engine without DM_PICTURE_FIT")

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        let row = try pictureRow(model)
        #expect(row.label == "Picture")
        #expect(row.value == "fit")
        #expect(row.note == LauncherProfile.stretchNote)
        guard case .choice(let options) = row.kind else { Issue.record("not a choice"); return }
        #expect(options.map(\.id) == ["fit", "stretch"] && options.map(\.label) == ["Fit", "Stretch"])

        model.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "stretch")
        #expect(try pictureRow(model).value == "stretch")
        await model.playNow(Fixtures.orbit)
        let launched = try #require(launcher.launched.last)
        #expect(launched.environment["DM_PICTURE_FIT"] == "stretch")
        let plan = EngineLaunchPlan.make(game: launched, appResources: box.root, documents: box.root, envFileText: nil)
        #expect(plan.environment["DM_PICTURE_FIT"] == "stretch")

        // Resetting back to Fit clears the stored override and sends Fit so a prior game's Stretch never leaks.
        model.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "fit")
        #expect(box.defaults(Fixtures.orbit).object(forKey: "launcher.DM_PICTURE_FIT") == nil)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_PICTURE_FIT"] == "fit")
    }

    @Test func stretchAndCustomViewportAreMutuallyExclusive() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let url = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var settings = try #require(json["settings"] as? [[String: Any]])
        settings.append([
            "env": "DM_VIEWPORT_CUSTOM", "kind": "toggle", "section": "Game",
            "label": "Custom viewport", "note": "", "default": "0", "on": "1", "off": "0",
        ])
        json["settings"] = settings
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        model.shellSettings.storeViewportCustom(true)

        // Enabling Stretch overrides even a shell-level Custom viewport default to off so Stretch is not silently blocked.
        model.change(Fixtures.orbit, setting: "DM_PICTURE_FIT", value: "stretch")
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_PICTURE_FIT"] == "stretch")
        #expect(launcher.launched.last?.environment["DM_VIEWPORT_CUSTOM"] == "0")

        // Re-enabling Custom viewport resets Picture back to Fit.
        model.change(Fixtures.orbit, setting: "DM_VIEWPORT_CUSTOM", value: "1")
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_VIEWPORT_CUSTOM"] == "1")
        #expect(launcher.launched.last?.environment["DM_PICTURE_FIT"] == "fit")
    }

    @Test func perGamePadLayoutPreventsShellPortraitPadLayoutFromLeaking() async throws {
        let box = try box()
        let url = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("launcher.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var settings = try #require(json["settings"] as? [[String: Any]])
        settings.append([
            "env": "DM_PROF_PAD_LAYOUT",
            "kind": "choice",
            "section": "Controls",
            "label": "Touch layout",
            "note": "",
            "default": "2",
            "options": [["0", "2D"], ["1", "3D"], ["2", "Tap"]]
        ])
        json["settings"] = settings
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        // Global shell sets landscape 2D + portrait 3D (DM_PROF_PAD_LAYOUT=0, DM_PAD_LAYOUT_PORTRAIT=1).
        model.shellSettings.storeTouchMode("2d", for: .landscape)
        model.shellSettings.storeTouchMode("3d", for: .portrait)
        #expect(model.shellSettings.gameDefaults["DM_PAD_LAYOUT_PORTRAIT"] == "1")

        // When the game has an explicit per-game pad layout choice, DM_PAD_LAYOUT_PORTRAIT must not leak into launchEnvironment or EngineLaunchPlan.
        model.change(Fixtures.orbit, setting: "DM_PROF_PAD_LAYOUT", value: "2")
        await model.playNow(Fixtures.orbit)
        let game = try #require(launcher.launched.last)
        #expect(game.environment["DM_PROF_PAD_LAYOUT"] == "2")
        #expect(game.environment["DM_PAD_LAYOUT_PORTRAIT"] == nil)
        let plan = EngineLaunchPlan.make(game: game, appResources: box.root, documents: box.root, envFileText: nil)
        #expect(plan.environment["DM_PROF_PAD_LAYOUT"] == "2")
        #expect(plan.environment["DM_PAD_LAYOUT_PORTRAIT"] == nil)

        // When the game follows the shell default, DM_PAD_LAYOUT_PORTRAIT still applies.
        model.change(Fixtures.orbit, setting: "DM_PROF_PAD_LAYOUT", value: "0")
        await model.playNow(Fixtures.orbit)
        let shellGame = try #require(launcher.launched.last)
        #expect(shellGame.environment["DM_PAD_LAYOUT_PORTRAIT"] == "1")
    }
}
