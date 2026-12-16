import Foundation
import Testing
import ShellUI
@testable import ShellHost

@Suite struct SettingsTests {
    private func profile(_ id: String = Fixtures.orbit) throws -> LauncherProfile {
        try LauncherProfile.parse(Data(contentsOf: Fixtures.gamesURL.appendingPathComponent(id).appendingPathComponent("launcher.json")))
    }

    @Test func defaultsComeFromTheProfile() throws {
        let box = try Sandbox()
        let store = GameSettingsStore(profile: try profile(), defaults: box.defaults(Fixtures.orbit))
        #expect(store.values() == ["DM_OPMODE": "1", "DM_SHOW_FPS": "0", "DM_UPSCALER": "off", "DM_UPSCALER_SHARPNESS": "0.5", "DM_RENDER_SCALE": "1.0"])
        #expect(!store.hasModifiedSettings)
    }

    @Test func aChangeIsKeptUnderTheLauncherKey() throws {
        let box = try Sandbox()
        let defaults = box.defaults(Fixtures.orbit)
        let store = GameSettingsStore(profile: try profile(), defaults: defaults)
        #expect(store.set("DM_SHOW_FPS", to: "1"))
        #expect(defaults.object(forKey: "launcher.DM_SHOW_FPS") as? String == "1")
        #expect(store.values()["DM_SHOW_FPS"] == "1")
        #expect(store.hasModifiedSettings)
        // A new store over the same suite, as after a relaunch.
        #expect(GameSettingsStore(profile: try profile(), defaults: box.defaults(Fixtures.orbit)).values()["DM_SHOW_FPS"] == "1")
    }

    @Test func onlyAChoiceThatDiffersFromTheDefaultIsStored() throws {
        let box = try Sandbox()
        let defaults = box.defaults(Fixtures.orbit)
        let store = GameSettingsStore(profile: try profile(), defaults: defaults)
        store.set("DM_RENDER_SCALE", to: "1.25")
        #expect(defaults.object(forKey: "launcher.DM_RENDER_SCALE") as? String == "1.25")
        store.set("DM_RENDER_SCALE", to: "1.00")   // a slider writes 1.00 for 1.0
        #expect(defaults.object(forKey: "launcher.DM_RENDER_SCALE") == nil)
        #expect(!store.hasModifiedSettings)
    }

    @Test func invalidValuesAreRefused() throws {
        let box = try Sandbox()
        let defaults = box.defaults(Fixtures.orbit)
        let store = GameSettingsStore(profile: try profile(), defaults: defaults)
        #expect(!store.set("DM_OPMODE", to: "7"))
        #expect(!store.set("DM_RENDER_SCALE", to: "9"))
        #expect(!store.set("DM_NOT_THERE", to: "1"))
        #expect(defaults.object(forKey: "launcher.DM_OPMODE") == nil)
    }

    @Test func aSavedValueTheGameNoLongerOffersReadsAsTheDefault() throws {
        let box = try Sandbox()
        let defaults = box.defaults(Fixtures.orbit)
        defaults.set("handheld-old", forKey: "launcher.DM_OPMODE")
        defaults.set(3, forKey: "launcher.DM_SHOW_FPS")   // not a string: ignored, as launcher.c would
        let store = GameSettingsStore(profile: try profile(), defaults: defaults)
        #expect(store.values()["DM_OPMODE"] == "1")
        #expect(store.values()["DM_SHOW_FPS"] == "0")
    }

    @Test func resetRestoresTheTestedDefaults() throws {
        let box = try Sandbox()
        let defaults = box.defaults(Fixtures.orbit)
        let store = GameSettingsStore(profile: try profile(), defaults: defaults)
        store.set("DM_OPMODE", to: "0"); store.set("DM_SHOW_FPS", to: "1"); store.set("DM_RENDER_SCALE", to: "0.75")
        #expect(store.hasModifiedSettings)
        store.reset()
        #expect(!store.hasModifiedSettings)
        #expect(store.values()["DM_OPMODE"] == "1")
        for s in try profile().settings { #expect(defaults.object(forKey: s.defaultsKey) == nil) }
    }

    @Test func gamesKeepTheirOwnChoices() throws {
        let box = try Sandbox()
        let a = GameSettingsStore(profile: try profile(Fixtures.orbit), defaults: box.defaults(Fixtures.orbit))
        let b = GameSettingsStore(profile: try profile(Fixtures.chain), defaults: box.defaults(Fixtures.chain))
        a.set("DM_SHOW_FPS", to: "1")
        #expect(b.values()["DM_SHOW_FPS"] == "0")
        b.reset()
        #expect(a.values()["DM_SHOW_FPS"] == "1")
        #expect(GameDefaults.suite(for: Fixtures.orbit) !== GameDefaults.suite(for: Fixtures.chain))
    }

    @Test func sectionsFollowTheListAndHideSubSettings() throws {
        let p = try profile()
        var values = GameSettingsStore(profile: p, defaults: try Sandbox().defaults("x")).values()
        var sections = SettingsPresenter.sections(profile: p, values: values)
        #expect(sections.map(\.title) == ["Game", "Performance"])
        #expect(sections[1].rows.map(\.id) == ["DM_UPSCALER", "DM_RENDER_SCALE"], "sharpness needs the upscaler on")
        values["DM_UPSCALER"] = "fsr"
        sections = SettingsPresenter.sections(profile: p, values: values)
        #expect(sections[1].rows.map(\.id) == ["DM_UPSCALER", "DM_UPSCALER_SHARPNESS", "DM_RENDER_SCALE"])
        let mode = sections[0].rows[0]
        #expect(mode.kind == .choice([SettingOption("1", "Docked"), SettingOption("0", "Handheld")]))
        #expect(sections[0].rows[1].kind == .toggle(on: "1", off: "0"))
        #expect(sections[1].rows[2].kind == .range(min: 0.5, max: 1.5, step: 0.05, unit: "×"))
        #expect(sections[1].rows[2].value == "1.0")
    }

    /// #453: a row whose value differs from the tested default is marked, a value from the shell's settings is not (it has its own mark).
    @Test func rowsThatDifferFromTheTestedDefaultAreMarked() throws {
        let p = try profile()
        var values = GameSettingsStore(profile: p, defaults: try Sandbox().defaults("x")).values()
        #expect(SettingsPresenter.sections(profile: p, values: values).flatMap(\.rows).allSatisfy { !$0.changed })
        values["DM_SHOW_FPS"] = "1"
        values["DM_RENDER_SCALE"] = "1.00"   // a slider's 1.00 is the default 1.0
        values["DM_OPMODE"] = "0"
        values["DM_UPSCALER"] = "fsr"
        let rows = SettingsPresenter.sections(profile: p, values: values, fromShell: ["DM_OPMODE"], fromEnvFile: ["DM_UPSCALER"]).flatMap(\.rows)
        #expect(rows.filter(\.changed).map(\.id) == ["DM_SHOW_FPS"])
        #expect(rows.filter(\.fromShell).map(\.id) == ["DM_OPMODE"])
        #expect(rows.filter(\.fromEnvFile).map(\.id) == ["DM_UPSCALER"])
    }

    /// #544: the HDR texture downsample only changes the CPU decode of BC textures, so a device that samples them itself does not see the row.
    @Test func theHDRTextureRowIsOnlyOnDevicesWithoutBCSupport() throws {
        let json = #"{"schema":1,"game":"0100F2C0115B6000","settings":[{"env":"DM_BC6H_RGB9E5","kind":"toggle","label":"Downsample HDR textures","note":"Saves memory","default":"0","section":"Performance"},{"env":"DM_SHOW_FPS","kind":"toggle","label":"FPS","note":"","default":"0","section":"Performance"}]}"#
        let p = try LauncherProfile.parse(Data(json.utf8))
        let without = SettingsPresenter.sections(profile: p, values: [:], capabilities: DeviceCapabilities(supportsBCTextureCompression: false))
        #expect(without[0].rows.map(\.id) == ["DM_BC6H_RGB9E5", "DM_SHOW_FPS"])
        let with = SettingsPresenter.sections(profile: p, values: [:], capabilities: DeviceCapabilities(supportsBCTextureCompression: true))
        #expect(with[0].rows.map(\.id) == ["DM_SHOW_FPS"])
        #expect(without[0].rows[0].value == "0", "the tested default stays off")
    }

    @MainActor @Test func romfsLanguagesSupplyTheGameLanguageRowWhenLauncherJSONHasNone() throws {
        let box = try Sandbox()
        let gameData = try box.giveAppData(Fixtures.orbit)
        try box.write("JPja USen CNzh TWzh\n0111\n", to: gameData.appendingPathComponent("romfs/System/RegionLangMask.txt"))

        let model = ShellHostModel(config: box.config())
        let detail = try #require(model.details.first { $0.id == Fixtures.orbit })
        let gameSection = try #require(detail.sections.first { $0.id == "Game" })
        let langRow = try #require(gameSection.rows.first { $0.id == "DM_LANG" })
        #expect(langRow.value == "en-US")
        if case .choice(let opts) = langRow.kind {
            #expect(opts.map(\.id) == ["en-US", "ja", "zh-Hant", "zh-Hans"])
        } else {
            Issue.record("expected DM_LANG to be a choice row")
        }

        model.change(Fixtures.orbit, setting: "DM_LANG", value: "zh-Hans")
        let updated = try #require(model.details.first { $0.id == Fixtures.orbit })
        #expect(updated.sections.first { $0.id == "Game" }?.rows.first { $0.id == "DM_LANG" }?.value == "zh-Hans")
    }

    @Test func fpsTargetHides40And120On60HzDisplaysWhilePreservingCurrentSelection() throws {
        let json = #"{"schema":1,"game":"0100F2C0115B6000","settings":[{"env":"DM_FPS_TARGET","kind":"choice","label":"Frame rate","note":"","default":"0","section":"Performance","options":[["0","Game default"],["30","30 fps"],["40","40 fps"],["60","60 fps"],["120","120 fps"]]}]}"#
        let p = try LauncherProfile.parse(Data(json.utf8))

        // 120Hz ProMotion keeps all options.
        let proMotion = SettingsPresenter.sections(
            profile: p,
            values: ["DM_FPS_TARGET": "60"],
            capabilities: DeviceCapabilities(supportsBCTextureCompression: true, maxDisplayFPS: 120)
        )
        if case .choice(let opts) = proMotion[0].rows[0].kind {
            #expect(opts.map(\.id) == ["0", "30", "40", "60", "120"])
        } else {
            Issue.record("expected choice row")
        }

        // 60Hz display hides 40 and 120 when neither is selected.
        let standard60 = SettingsPresenter.sections(
            profile: p,
            values: ["DM_FPS_TARGET": "60"],
            capabilities: DeviceCapabilities(supportsBCTextureCompression: true, maxDisplayFPS: 60)
        )
        if case .choice(let opts) = standard60[0].rows[0].kind {
            #expect(opts.map(\.id) == ["0", "30", "60"])
        } else {
            Issue.record("expected choice row")
        }

        // 60Hz display preserves the currently active 40 or 120 selection so saved/env values remain visible.
        let kept40 = SettingsPresenter.sections(
            profile: p,
            values: ["DM_FPS_TARGET": "40"],
            capabilities: DeviceCapabilities(supportsBCTextureCompression: true, maxDisplayFPS: 60)
        )
        if case .choice(let opts) = kept40[0].rows[0].kind {
            #expect(opts.map(\.id) == ["0", "30", "40", "60"])
        } else {
            Issue.record("expected choice row")
        }

        let kept120 = SettingsPresenter.sections(
            profile: p,
            values: ["DM_FPS_TARGET": "120"],
            capabilities: DeviceCapabilities(supportsBCTextureCompression: true, maxDisplayFPS: 60)
        )
        if case .choice(let opts) = kept120[0].rows[0].kind {
            #expect(opts.map(\.id) == ["0", "30", "60", "120"])
        } else {
            Issue.record("expected choice row")
        }
    }
}
