import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher

/// The German catalog (L10n.de) has to read as German and keep the text rules of the shared table.
/// Completeness and placeholders for every language are in NXCoreTests/LocalizationRulesTests.swift.
final class GermanLocalizationTests: IsolatedDefaultsTestCase {
    /// Keys whose German text is the English text on purpose: names, units and button letters.
    private let sameAsEnglish: Set<String> = [
        // Standard is German too. The coordinate labels and input names stay the same.
        "launch.opt.DM_MOTION_AXES.x,y,z", "launch.opt.DM_MOTION_AXES.x,-z,y", "launch.opt.DM_MOTION_AXES.x,z,-y",
        "launch.set.motionPreview.gameController", "launch.set.motionPreview.hid",
        "library.chip.both", "shell.choiceLauncher", "onboarding.xcode.section", "onboarding.step.xcode", "files.optional",
        "onboarding.platform.mac", "onboarding.platform.iphone", "onboarding.setup.metal",
        "onboarding.background.python", "onboarding.background.dotnet",
        "onboarding.demo.mario", "msg.ipaAt", "console.kind.gamepad", "console.platform.mac",
        "console.platform.iphone", "console.version", "console.builds.more", "console.fps30", "console.fps60", "saves.toDevice",
        "saves.toMac", "cheats.title", "section.app", "app.version", "nav.builds", "library.ok", "build.ios", "data.update", "data.keys", "delete.part.ipa",
        "dep.iossdk", "dep.tool.xcodegen", "dep.tool.zstd", "dep.tool.spirv-cross", "dep.tool.glslangValidator",
        "dep.glslang", "dep.xcode", "dep.metal", "dep.brew", "dep.xcodegen", "dep.zstd", "dep.spirv.win",
        "dep.zstd.win", "dep.spirv", "dep.dotnet", "dep.vcredist", "dep.phase.download", "dep.python.hint",
        "controls.fn.A", "controls.fn.B", "controls.fn.X", "controls.fn.Y", "controls.fn.L", "controls.fn.R",
        "controls.fn.ZL", "controls.fn.ZR", "controls.fn.Plus", "controls.fn.Minus", "launch.mods", "artwork.screenshot",
        "update.pill", "launch.opt.DM_OPMODE.0", "launch.opt.NXKIT_OP_MODE.handheld", "launch.opt.DM_PRESENT_UPSCALE.off",
        "launch.opt.DM_FPS_TARGET.30", "launch.opt.DM_FPS_TARGET.40", "launch.opt.DM_FPS_TARGET.60", "launch.opt.DM_FPS_TARGET.120", "launch.set.DM_HDR", "launch.opt.DM_HDR.1", "launch.opt.DM_DISPLAY_RES.720", "launch.opt.DM_DISPLAY_RES.1080", "launch.opt.DM_DISPLAY_RES.1440", "launch.opt.DM_DISPLAY_RES.2160", "launch.opt.DM_PRESENT_UPSCALE.metalfx", "launch.opt.DM_UPSCALER.metalfx",
        "launch.opt.DM_SCREEN_ASPECT.0", "launch.opt.DM_SCREEN_ASPECT.1.6", "launch.opt.DM_NVN_TEX_MIP_SKIP.0",   // 16:9 (Switch), MacBook (16:10) and Original read the same in German
        "launch.opt.DM_NVN_ANISO.2", "launch.opt.DM_NVN_ANISO.4", "launch.opt.DM_NVN_ANISO.8", "launch.opt.DM_NVN_ANISO.16",
        "switch2.badge",   // the console's name
        "nxkit.name", "nxkit.version",   // the engine's name and its version number
        "ios.ui.switch2Badge", "appearance.system", "settings.language.system", "sort.name", "launch.opt.DM_PRESENT_INTERVAL.display", "launch.opt.DM_PRESENT_INTERVAL.game",   // the console's name, System, Name, the frame rates
        // Steam Controller names and button labels, and Touchscreen, read the same in German.
        "controls.steam.title", "controls.steam.Guide", "controls.steam.mode.4", "controls.steam.L4", "controls.steam.L5", "controls.steam.R4", "controls.steam.R5",
        "console.mapping.place.Plus", "console.mapping.place.Minus",   // the Switch's Plus and Minus buttons, as German writes them
        // The iOS shell's words that German writes as English does: OK, the controller, the Switch's Minus and Plus buttons, Version.
        // Every other ios.* key needs a German text that differs (ShellStringsTests in frontend-ios checks all seven languages).
        "ingame.touchL3R3", "ios.host.touchMenuL3R3",
        "ios.host.ok", "ios.host.shellName", "ios.host.padController", "ios.host.cheats.menu.title", "ios.host.amiibo.menuTitle", "ios.ui.padController", "ios.ui.padMinus", "ios.ui.padPlus", "ios.ui.version", "ios.ui.gameVersionLabel", "ios.ui.cheats.title",
        "macMenu.amiibo.menu", "macMenu.amiibo.ok", "macMenu.cheats.detailsLabel", "macMenu.cheats.foundItem", "macMenu.cheats.menu", "macMenu.cheats.panelTitle", "macMenu.cheats.sectionFormat", "macMenu.settings.handheld", "macMenu.window.hdr", "macMenu.window.hdrBt2446",
        // Console mode's game page and Builds page (#816): Builds, Build, Cheats, Version and Status read the same in German.
        "console.builds", "console.tab.build", "console.tab.cheats", "console.gamePage.version", "console.gamePage.status",
        // Brand and device names on the batch refresh badge and platform tags.
        "batchRefresh.versionBadge", "batchRefresh.platformIOS", "batchRefresh.platformMac",
        "library.section.mac", "library.section.mobile",
        "engine.platform.macOnly", "engine.platform.macIOS", "engine.scope.kws", "engine.scope.noLagKart",
        "savesloc.kind.checkpoint", "savesloc.kind.checkpointTid", "savesloc.kind.jksv", "savesloc.kind.jksvTid",
        "savesloc.snapshot",
        "amiibo.menuButton",
        // Numeric percentages and shader cap counts read the same in German.
        "launch.opt.DM_STICK_DEADZONE_L.5", "launch.opt.DM_STICK_DEADZONE_L.10", "launch.opt.DM_STICK_DEADZONE_L.15",
        "launch.opt.DM_STICK_DEADZONE_L.20", "launch.opt.DM_STICK_DEADZONE_L.25", "launch.opt.DM_STICK_DEADZONE_L.30",
        "launch.opt.DM_STICK_DEADZONE_L.40", "launch.opt.DM_STICK_DEADZONE_L.50",
        "launch.opt.DM_STICK_DEADZONE_R.5", "launch.opt.DM_STICK_DEADZONE_R.10", "launch.opt.DM_STICK_DEADZONE_R.15",
        "launch.opt.DM_STICK_DEADZONE_R.20", "launch.opt.DM_STICK_DEADZONE_R.25", "launch.opt.DM_STICK_DEADZONE_R.30",
        "launch.opt.DM_STICK_DEADZONE_R.40", "launch.opt.DM_STICK_DEADZONE_R.50",
        "launch.opt.DM_PSO_WARM_MAX.3000", "launch.opt.DM_PSO_WARM_MAX.6000", "launch.opt.DM_PSO_WARM_MAX.12000",
        "launch.opt.DM_PSO_WARM_MAX.20000", "launch.opt.DM_PSO_WARM_MAX.30000",
    ]

    func testGermanIsNotLeftInEnglish() {
        for (key, row) in L10n.table where !sameAsEnglish.contains(key) {
            XCTAssertNotEqual(L10n.de[key], row.en, "\(key) has the English text in the German table")
        }
    }

    func testGermanFollowsTheTextRules() {
        for (key, row) in L10n.table {
            let de = L10n.string(key, .de)
            XCTAssertFalse(de.contains(";") || de.contains("\u{FF1B}"), "\(key) has a semicolon")
            XCTAssertFalse(de.contains("..."), "\(key) spells the ellipsis with three dots")
            XCTAssertEqual(row.en.contains("\u{2026}"), de.contains("\u{2026}"), "\(key): ellipsis differs from English")
            XCTAssertFalse(de.contains("\u{201C}") && !de.contains("\u{201E}"), "\(key) quotes with English marks")
            if !row.en.contains("NX2Apple") { XCTAssertFalse(de.contains("NX2Apple"), "\(key) adds the product name") }
            XCTAssertEqual(de, de.trimmingCharacters(in: .whitespaces) + (de.hasSuffix(": ") ? " " : ""), "\(key) has stray spaces")
        }
    }

    func testGermanCatalogIsUsed() {
        XCTAssertEqual(Lang("de").name, "Deutsch")
        XCTAssertEqual(L10n.string("onboarding.start", .de), "Los geht\u{2019}s")
        XCTAssertEqual(L10n.string("onboarding.later", .de), "Sp\u{e4}ter einrichten")
        XCTAssertEqual(L10n.string("dep.recheck", .de), "Erneut pr\u{fc}fen")
        XCTAssertEqual(L10n.string("saves.cancel", .de), "Abbrechen")
        XCTAssertEqual(Lang.find("de"), .de)
    }

    /// The picker shows each language by its own name, which comes from the `_language` entry of its file.
    func testLanguageNamesAreTheLanguagesOwnNames() {
        let endonyms = ["zh": "中文", "en": "English", "sv": "Svenska", "de": "Deutsch", "fr": "Français"]
        for (code, name) in endonyms { XCTAssertEqual(Lang(code).name, name, code) }
    }
}

/// The opt-in capture tests render in English (and Chinese). Set `NX_CAPTURE_LANG=de` (or `sv`, `zh`)
/// to render them all in that language instead, for example into /tmp/de-shots.
enum CaptureLanguage {
    private static var chosen: Lang? { ProcessInfo.processInfo.environment["NX_CAPTURE_LANG"].flatMap { Lang.find($0) } }
    static func current(_ fallback: Lang) -> Lang { chosen ?? fallback }
    static func all(_ fallback: [Lang]) -> [Lang] { chosen.map { [$0] } ?? fallback }
}
