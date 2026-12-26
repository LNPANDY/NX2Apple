import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher

/// The French overlay reads as French: nothing is left in English but the listed names. Completeness and placeholders for every
/// language are in NXCoreTests/LocalizationRulesTests.swift.
final class FrenchLocalizationTests: IsolatedDefaultsTestCase {
    /// Keys whose French text is the English one on purpose: names, units, button letters, codes.
    static let sameAsEnglish: Set<String> = [
        // Axes and Standard are French too. The coordinate labels and input names stay the same.
        "launch.set.DM_MOTION_AXES", "launch.opt.DM_MOTION_AXES.x,y,z", "launch.opt.DM_MOTION_AXES.x,-z,y",
        "launch.opt.DM_MOTION_AXES.x,z,-y", "launch.set.motionPreview.gameController", "launch.set.motionPreview.hid",
        "library.chip.both", "shell.choiceLauncher", "onboarding.xcode.section", "onboarding.step.xcode",
        "onboarding.platform.mac", "onboarding.platform.iphone", "onboarding.background.python",
        "onboarding.background.dotnet", "onboarding.demo.mario",
        "console.platform.mac", "console.platform.iphone", "console.version", "console.builds.more",
        "saves.toDevice", "saves.toMac", "section.app", "app.version", "library.ok",
        "build.ios", "data.keys", "delete.part.ipa", "dep.tool.xcodegen",
        "dep.tool.zstd", "dep.tool.spirv-cross", "dep.tool.glslangValidator", "diag.title", "dep.brew",
        "dep.spirv.win", "dep.zstd.win", "dep.python.hint", "controls.mode.auto", "controls.fn.A",
        "controls.fn.B", "controls.fn.X", "controls.fn.Y", "controls.fn.L", "controls.fn.R",
        "controls.fn.ZL", "controls.fn.ZR", "controls.fn.Plus", "controls.fn.Minus", "launch.mods",
        "pad.options", "engine.channel.stable", "launch.set.DM_HDR", "launch.opt.DM_HDR.1", "launch.opt.DM_DISPLAY_RES.720", "launch.opt.DM_DISPLAY_RES.1080", "launch.opt.DM_DISPLAY_RES.1440", "launch.opt.DM_DISPLAY_RES.2160", "launch.opt.DM_PRESENT_UPSCALE.off", "launch.opt.DM_PRESENT_UPSCALE.metalfx", "launch.opt.DM_UPSCALER.metalfx", "launch.opt.DM_ROTATION.portrait", "launch.opt.DM_SCREEN_ASPECT.0", "launch.opt.DM_SCREEN_ASPECT.1.6", "launch.opt.DM_NVN_TEX_MIP_SKIP.0", "launch.opt.DM_NVN_ANISO.2", "launch.opt.DM_NVN_ANISO.4", "launch.opt.DM_NVN_ANISO.8", "launch.opt.DM_NVN_ANISO.16", "key.tab",
        "switch2.badge",   // the console's name
        "nxkit.name", "nxkit.version",   // the engine's name and its version number
        "ios.ui.switch2Badge",   // the console's name
        "console.mapping.place.Plus", "console.menu", "console.mapping.group.menus",   // the Switch's Plus button, and Menu and Menus, as French writes them
        // Steam Controller names retained in French.
        "controls.steam.title", "controls.steam.L4", "controls.steam.L5", "controls.steam.R4", "controls.steam.R5", "controls.steam.Guide",
        "buildfiles.total",   // Total reads the same in French
        "build.destination",   // Destination, the build page's section
        "console.gamePage.version",   // Version, the game page's fact (#816)
        // Shell and Mac in-game menu words shared by English and French.
        "ingame.touchL3R3", "ios.host.touchMenuL3R3",
        "ios.host.ok", "ios.host.shellName", "ios.host.amiibo.menuTitle", "ios.ui.interface", "ios.ui.padPlus", "ios.ui.version", "ios.ui.touchEditorPortrait", "ios.ui.gameVersionLabel",
        "macMenu.amiibo.menu", "macMenu.amiibo.ok", "macMenu.cheats.foundItem", "macMenu.cheats.sectionFormat", "macMenu.window.hdr", "macMenu.window.hdrBt2446",
        // Brand and device names on the batch refresh badge and platform tags.
        "batchRefresh.versionBadge", "batchRefresh.platformIOS", "batchRefresh.platformMac",
        "library.section.mac", "library.section.mobile",
        "engine.platform.macOnly", "engine.platform.macIOS", "engine.scope.kws", "engine.scope.noLagKart",
        "savesloc.kind.checkpoint", "savesloc.kind.checkpointTid", "savesloc.kind.jksv", "savesloc.kind.jksvTid",
        "amiibo.menuButton",
        // Numeric percentages and shader cap counts read the same in French.
        "launch.opt.DM_STICK_DEADZONE_L.5", "launch.opt.DM_STICK_DEADZONE_L.10", "launch.opt.DM_STICK_DEADZONE_L.15",
        "launch.opt.DM_STICK_DEADZONE_L.20", "launch.opt.DM_STICK_DEADZONE_L.25", "launch.opt.DM_STICK_DEADZONE_L.30",
        "launch.opt.DM_STICK_DEADZONE_L.40", "launch.opt.DM_STICK_DEADZONE_L.50",
        "launch.opt.DM_STICK_DEADZONE_R.5", "launch.opt.DM_STICK_DEADZONE_R.10", "launch.opt.DM_STICK_DEADZONE_R.15",
        "launch.opt.DM_STICK_DEADZONE_R.20", "launch.opt.DM_STICK_DEADZONE_R.25", "launch.opt.DM_STICK_DEADZONE_R.30",
        "launch.opt.DM_STICK_DEADZONE_R.40", "launch.opt.DM_STICK_DEADZONE_R.50",
        "launch.opt.DM_PSO_WARM_MAX.3000", "launch.opt.DM_PSO_WARM_MAX.6000", "launch.opt.DM_PSO_WARM_MAX.12000",
        "launch.opt.DM_PSO_WARM_MAX.20000", "launch.opt.DM_PSO_WARM_MAX.30000",
    ]

    func testNothingIsLeftInEnglishButTheListedNames() {
        let english = L10n.table.compactMap { key, row in L10n.fr[key] == row.en ? key : nil }
        XCTAssertEqual(Set(english), Self.sameAsEnglish)
    }

    func testFrenchIsSelectedAndReadsItsCatalog() {
        XCTAssertEqual(Lang.find("fr"), .fr)
        XCTAssertEqual(Lang("fr").name, "Français", "a language's name is in that language")
        XCTAssertEqual(L10n.string("onboarding.start", .fr), "Commencer")
        XCTAssertEqual(L10n.string("onboarding.platform.title", .fr), "Où souhaitez-vous jouer ?")
        XCTAssertEqual(String(format: L10n.string("onboarding.stepCount", .fr), 2, 6), "Étape 2 sur 6")
    }
}
