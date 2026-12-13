import Foundation
import Testing
@testable import ShellHost
import ShellUI

@MainActor @Suite struct ShellInGameMenuTests {
    private static let mixedProfileJSON = """
    {
      "schema": 1,
      "game": "0100000000010000",
      "settings": [
        {"env":"DM_METAL_HUD","kind":"toggle","section":"Graphics","label":"Performance overlay","note":"","default":"0","on":"1","off":"0"},
        {"env":"DM_TOUCH_HAPTICS","kind":"toggle","section":"Controls","label":"Button haptics","note":"","default":"1","on":"1","off":"0"},
        {"env":"DM_RUMBLE","kind":"toggle","section":"Controls","label":"Rumble","note":"","default":"1","on":"1","off":"0"},
        {"env":"DM_TOUCH_SIZE","kind":"choice","section":"Controls","label":"Touch size","note":"","default":"medium","options":[["small","Small"],["medium","Medium"],["large","Large"]]},
        {"env":"DM_TOUCH_STICK","kind":"choice","section":"Controls","label":"Left stick","note":"","default":"corner","options":[["corner","Corner"],["higher","Higher"],["inward","Inward"]]},
        {"env":"DM_SHOW_FPS","kind":"toggle","section":"Graphics","label":"Frame-rate counter","note":"","default":"0","on":"1","off":"0"},
        {"env":"DM_OPMODE","kind":"choice","section":"Game","label":"Console mode","note":"","default":"1","options":[["1","Docked"],["0","Handheld"]]},
        {"env":"DM_PICTURE_FIT","kind":"choice","section":"Graphics","label":"Picture","note":"","default":"fit","options":[["fit","Fit"],["fill","Fill"]]},
        {"env":"DM_ROTATION","kind":"choice","section":"Game","label":"Rotation","note":"","default":"auto","options":[["auto","Automatic"],["landscape","Landscape"],["portrait","Portrait"]]},
        {"env":"DM_AUDIO_MIX","kind":"toggle","section":"Audio","label":"Mix with other audio","note":"","default":"0","on":"1","off":"0"},
        {"env":"DM_AUDIO_MUTE","kind":"toggle","section":"Game","label":"Mute sound","note":"","default":"0","on":"1","off":"0"},
        {"env":"DM_VIEWPORT_CUSTOM","kind":"toggle","section":"Game","label":"Custom viewport","note":"","default":"0","on":"1","off":"0"},
        {"env":"DM_VIEWPORT_SCALE","kind":"range","section":"Game","label":"Picture size","note":"","default":"1.00","min":0.6,"max":1.0,"step":0.05,"needs":"DM_VIEWPORT_CUSTOM=1"},
        {"env":"DM_VIEWPORT_X","kind":"range","section":"Game","label":"Horizontal position","note":"","default":"0","min":-1.0,"max":1.0,"step":0.25,"needs":"DM_VIEWPORT_CUSTOM=1"},
        {"env":"DM_VIEWPORT_Y","kind":"range","section":"Game","label":"Vertical position","note":"","default":"0","min":-1.0,"max":1.0,"step":0.25,"needs":"DM_VIEWPORT_CUSTOM=1"},
        {"env":"DM_LANG","kind":"choice","section":"Game","label":"Game language","note":"","default":"en-US","options":[["en-US","American English"],["ja","Japanese"]]},
        {"env":"DM_RENDER_SCALE","kind":"range","section":"Performance","label":"Render scale","note":"","default":"1.0","min":0.5,"max":1.5,"step":0.05}
      ]
    }
    """

    @Test func allowlistOrderAndExclusion() throws {
        let profile = try LauncherProfile.parse(Data(Self.mixedProfileJSON.utf8))
        let payload = ShellInGameMenu.build(profile: profile, titleID: Fixtures.orbit, shellDefaults: [:])
        #expect(payload.suiteName == GameDefaults.suitePrefix + Fixtures.orbit)
        #expect(payload.items.map(\.env) == [
            "DM_OPMODE",
            "DM_VIEWPORT_CUSTOM", "DM_VIEWPORT_SCALE", "DM_VIEWPORT_X", "DM_VIEWPORT_Y",
            "DM_ROTATION", "DM_SHOW_FPS", "DM_AUDIO_MIX", "DM_AUDIO_MUTE", "DM_METAL_HUD",
        ])
        let scale = try #require(payload.items.first { $0.env == "DM_VIEWPORT_SCALE" })
        #expect(scale.min == 0.6 && scale.max == 1.0 && scale.step == 0.05)
        #expect(scale.needs == "DM_VIEWPORT_CUSTOM=1")
        #expect(scale.accepts("0.85") && !scale.accepts("0.50"))

        let excluded: Set<String> = ["DM_TOUCH_HAPTICS", "DM_RUMBLE", "DM_TOUCH_SIZE", "DM_TOUCH_STICK", "DM_LANG", "DM_RENDER_SCALE"]
        #expect(Set(payload.items.map(\.env)).isDisjoint(with: excluded))
    }

    @Test func allowlistMatchesEngineAndWindowsMirrors() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let expected = Set(ShellInGameMenu.allowedEnvs)

        let winLauncher = try String(
            contentsOf: repoRoot.appendingPathComponent("frontend-qt/nspb_qt/win/ios/Launcher.m"),
            encoding: .utf8
        )
        let winStart = try #require(winLauncher.range(of: "nspb_shell_menu_allowlist")?.upperBound)
        let winEnd = try #require(winLauncher.range(of: "]];", range: winStart..<winLauncher.endIndex)?.lowerBound)
        let winEnvs = Set(
            winLauncher[winStart..<winEnd]
                .matches(of: /@"(DM_[A-Z0-9_]+)"/)
                .map { String($0.1) }
        )
        #expect(winEnvs == expected)

        let engineMenuURL = repoRoot.appendingPathComponent("engine/dm/ios/Sources/GameMenu.swift")
        if FileManager.default.fileExists(atPath: engineMenuURL.path) {
            let engineMenu = try String(contentsOf: engineMenuURL, encoding: .utf8)
            let engStart = try #require(engineMenu.range(of: "shellMenuAllowlist")?.upperBound)
            let engEnd = try #require(engineMenu.range(of: "]", range: engStart..<engineMenu.endIndex)?.lowerBound)
            let engEnvs = Set(
                engineMenu[engStart..<engEnd]
                    .matches(of: /"(DM_[A-Z0-9_]+)"/)
                    .map { String($0.1) }
            )
            #expect(engEnvs == expected)
        }
    }

    @Test func pictureShapeRowStaysOnStartScreenNotInLiveMenu() throws {
        let profileWithShapeJSON = """
        {
          "schema": 1,
          "game": "01006F8002326000",
          "settings": [
            {"env":"DM_ROTATION","kind":"choice","section":"Game","label":"Rotation","note":"","default":"auto","options":[["auto","Automatic"],["landscape","Landscape"],["portrait","Portrait"]]},
            {"env":"DM_SCREEN_ASPECT","kind":"choice","section":"Game","label":"Picture shape","note":"","default":"auto","options":[["auto","Match screen"],["portrait-full","Portrait full screen"],["1.43","iPhone Duo screen (1.43:1)"],["0","16:9 (Switch)"]]}
          ]
        }
        """
        let profile = try LauncherProfile.parse(Data(profileWithShapeJSON.utf8))
        let payload = ShellInGameMenu.build(profile: profile, titleID: Fixtures.orbit, shellDefaults: [:])
        #expect(payload.items.map(\.env) == ["DM_ROTATION"])
        let lprojPath = try #require(ShellStrings.bundle.path(forResource: "zh-Hans", ofType: "lproj"))
        let zhBundle = try #require(Bundle(path: lprojPath))
        #expect(ShellStrings.setting("Portrait full screen", bundle: zhBundle) == "竖框全面屏")
        #expect(ShellStrings.setting("Taller shapes render more pixels and can increase GPU time and heat. Portrait full screen extends the portrait picture to the top of the screen past the Dynamic Island.", bundle: zhBundle) == "更高的画面比例会渲染更多像素，可能增加 GPU 耗时与发热。选择竖框全面屏时，竖屏画面会延伸至屏幕顶部并越过灵动岛。")
    }

    @Test func localizesMenuUsingBundle() throws {
        let profile = try LauncherProfile.parse(Data(Self.mixedProfileJSON.utf8))
        let expected: [(lang: String, consoleMode: String, docked: String, fps: String)] = [
            ("zh-Hans", "主机模式", "底座模式", "帧率显示"),
            ("ja", "本体モード", "TV モード", "フレームレート表示"),
            ("de", "Konsolenmodus", "Angedockt", "Bildraten-Anzeige"),
        ]

        for entry in expected {
            let lprojPath = try #require(ShellStrings.bundle.path(forResource: entry.lang, ofType: "lproj"))
            let bundle = try #require(Bundle(path: lprojPath))
            let payload = ShellInGameMenu.build(profile: profile, titleID: Fixtures.orbit, shellDefaults: [:], bundle: bundle)

            let opmode = try #require(payload.items.first { $0.env == "DM_OPMODE" })
            #expect(opmode.label == entry.consoleMode)
            #expect(opmode.label != "Console mode")
            #expect(opmode.options?.first { $0[0] == "1" }?[1] == entry.docked)
            #expect(opmode.options?.first { $0[0] == "0" }?[1] != "Handheld" || entry.lang == "de")

            let fps = try #require(payload.items.first { $0.env == "DM_SHOW_FPS" })
            #expect(fps.label == entry.fps)
            #expect(fps.label != "Frame-rate counter")

            #expect(payload.items.first { $0.env == "DM_PICTURE_FIT" } == nil)

            let audioMix = try #require(payload.items.first { $0.env == "DM_AUDIO_MIX" })
            #expect(audioMix.label != "Mix with other audio")

            let audioMute = try #require(payload.items.first { $0.env == "DM_AUDIO_MUTE" })
            #expect(audioMute.label != "Mute sound")

            let hud = try #require(payload.items.first { $0.env == "DM_METAL_HUD" })
            #expect(hud.label != "Performance overlay")
        }
    }

    @Test func twoWayPersistenceCancellationAndReturnNotification() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shellDefaults = TestDefaults.make("t-shell")
        let shell = ShellSettingsStore(defaults: shellDefaults)
        shell.storeShowFPS(true)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.waitForDataChecks()

        await model.playNow(Fixtures.orbit)
        let firstLaunch = try #require(launcher.launched.last)
        #expect(firstLaunch.environment["DM_SHOW_FPS"] == "1")
        let encoded = try #require(firstLaunch.environment["DM_SHELL_MENU"])
        let payload = try JSONDecoder().decode(ShellInGameMenu.Payload.self, from: Data(encoded.utf8))
        #expect(payload.suiteName == GameDefaults.suitePrefix + Fixtures.orbit)
        let fpsItem = try #require(payload.items.first { $0.env == "DM_SHOW_FPS" })
        #expect(fpsItem.effectiveDefault == "1")

        // Plant an unscanned DLC marker on disk to verify return refresh does not rescan disk.
        try box.write("", to: box.appData.appendingPathComponent(Fixtures.orbit).appendingPathComponent("aoc/0.img"))

        let gameDefaults = box.defaults(Fixtures.orbit)
        ShellInGameMenu.persistSelection(payload: payload, env: "DM_SHOW_FPS", value: "0", defaults: gameDefaults)
        #expect(gameDefaults.object(forKey: "launcher.DM_SHOW_FPS") as? String == "0")

        NotificationCenter.default.post(name: ShellHostModel.didReturnToLibraryNotification, object: nil)
        func detail() throws -> GameDetail {
            try #require(model.details.first { $0.id == Fixtures.orbit })
        }
        func fpsValue() throws -> String? {
            try detail().sections.flatMap(\.rows).first { $0.id == "DM_SHOW_FPS" }?.value
        }

        for _ in 0..<50 where (try? fpsValue()) != "0" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(try fpsValue() == "0")
        #expect(try detail().hasModifiedSettings)
        #expect(try detail().dlc == "No additional content")

        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_SHOW_FPS"] == "0")

        // Reverting to effectiveDefault removes the override key via cancellation rule.
        ShellInGameMenu.persistSelection(payload: payload, env: "DM_SHOW_FPS", value: "1", defaults: gameDefaults)
        #expect(gameDefaults.object(forKey: "launcher.DM_SHOW_FPS") == nil)

        NotificationCenter.default.post(name: ShellHostModel.didReturnToLibraryNotification, object: nil)
        for _ in 0..<50 where (try? fpsValue()) != "1" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(try fpsValue() == "1")
        #expect(try !detail().hasModifiedSettings)
    }

    @Test func cheatsMenuTextEncodesEveryFieldAcrossLocales() throws {
        for code in ["en", "zh-Hans", "ja", "de"] {
            let lprojURL = try #require(HostStrings.bundle.url(forResource: code, withExtension: "lproj"))
            let bundle = try #require(Bundle(url: lprojURL))
            let encoded = try #require(ShellCheatsMenuText.encode(bundle: bundle))
            let decoded = try JSONDecoder().decode(ShellCheatsMenuText.self, from: Data(encoded.utf8))
            let mirror = Mirror(reflecting: decoded)
            #expect(mirror.children.count == 38)
            for child in mirror.children {
                let value = try #require(child.value as? String)
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if code == "zh-Hans" {
                #expect(decoded.cheatsTitle == "金手指")
                #expect(decoded.scannerTitle == "内存数值搜索")
            } else if code == "en" {
                #expect(decoded.cheatsTitle == "Cheats")
                #expect(decoded.scannerTitle == "Memory Scanner")
            }
        }
    }

    @Test func returnToLibraryRefreshesCheatsSummarySavedInGame() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("t-cheats-menu"))
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.waitForDataChecks()

        await model.playNow(Fixtures.orbit)
        let launch = try #require(launcher.launched.last)
        let encoded = try #require(launch.environment["DM_CHEATS_MENU_TEXT"])
        let decoded = try JSONDecoder().decode(ShellCheatsMenuText.self, from: Data(encoded.utf8))
        #expect(!decoded.cheatsTitle.isEmpty)

        // Simulate the in-game scanner appending a cheat file while running.
        let cheatsDir = box.appData.appendingPathComponent(Fixtures.orbit).appendingPathComponent("cheats")
        try FileManager.default.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        try "[Scan 999]\n04100000 00001234 000003E7\n".write(
            to: cheatsDir.appendingPathComponent("0123456789ABCDEF.txt"),
            atomically: true,
            encoding: .utf8
        )

        NotificationCenter.default.post(name: ShellHostModel.didReturnToLibraryNotification, object: nil)
        func detail() throws -> GameDetail {
            try #require(model.details.first { $0.id == Fixtures.orbit })
        }
        for _ in 0..<50 where (try? detail().cheatsSummary?.totalCount) != 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let summary = try #require(try detail().cheatsSummary)
        #expect(summary.totalCount == 1)
    }

    @Test func amiiboMenuTextEncodesEveryFieldAcrossAllShellLocales() throws {
        let locales = ["en", "zh-Hans", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "sv"]
        for code in locales {
            let lprojURL = try #require(HostStrings.bundle.url(forResource: code, withExtension: "lproj"))
            let bundle = try #require(Bundle(url: lprojURL))
            let encoded = try #require(ShellAmiiboMenuText.encode(bundle: bundle))
            let decoded = try JSONDecoder().decode(ShellAmiiboMenuText.self, from: Data(encoded.utf8))
            let mirror = Mirror(reflecting: decoded)
            #expect(mirror.children.count == 11)
            for child in mirror.children {
                let value = try #require(child.value as? String)
                #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(!value.contains(";") && !value.contains("；"))
            }
            #expect(decoded.removeAction.contains("%@"))
            if code == "zh-Hans" {
                #expect(decoded.scanAction == "扫描 Amiibo…")
                #expect(decoded.removeAction == "移开 %@")
            } else if code == "en" {
                #expect(decoded.scanAction == "Scan Amiibo…")
                #expect(decoded.removeAction == "Remove %@")
            }
        }
    }

    @Test func launchEnvironmentInjectsAmiiboMenuText() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("t-amiibo-menu"))
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.waitForDataChecks()

        await model.playNow(Fixtures.orbit)
        let launch = try #require(launcher.launched.last)
        let encoded = try #require(launch.environment["DM_AMIIBO_MENU_TEXT"])
        let decoded = try JSONDecoder().decode(ShellAmiiboMenuText.self, from: Data(encoded.utf8))
        #expect(decoded.menuTitle == "Amiibo")
        #expect(decoded.removeAction.contains("%@"))
    }

    @Test func screenshotTextEncodesEveryLineAcrossAllShellLocales() throws {
        let locales = ["en", "zh-Hans", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "sv"]
        for code in locales {
            let lprojURL = try #require(HostStrings.bundle.url(forResource: code, withExtension: "lproj"))
            let bundle = try #require(Bundle(url: lprojURL))
            let lines = ShellHostModel.screenshotText(bundle: bundle).components(separatedBy: "\n")
            #expect(lines.count == 4, "expected 4 screenshot toast lines for \(code)")
            for line in lines {
                #expect(!line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(!line.contains(";") && !line.contains("；"))
            }
            if code == "zh-Hans" {
                #expect(lines == ["正在保存截图…", "截图已保存到相册", "截图已保存到“文件”", "截图保存失败"])
            } else if code == "en" {
                #expect(lines == ["Saving screenshot…", "Screenshot saved to Photos", "Screenshot saved to Files", "Screenshot not saved"])
            }
        }
    }

    @Test func launchEnvironmentInjectsScreenshotText() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("t-screenshot-toast"))
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.waitForDataChecks()

        await model.playNow(Fixtures.orbit)
        let launch = try #require(launcher.launched.last)
        let raw = try #require(launch.environment["DM_SCREENSHOT_TEXT"])
        let lines = raw.components(separatedBy: "\n")
        #expect(lines.count == 4)
        #expect(lines[0] == "Saving screenshot…")
        #expect(lines[1] == "Screenshot saved to Photos")
        #expect(lines[2] == "Screenshot saved to Files")
        #expect(lines[3] == "Screenshot not saved")
    }
}
