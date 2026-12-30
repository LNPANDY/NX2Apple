import Foundation
import Testing
@testable import ShellHost

@Suite struct EngineLaunchPlanTests {
    /// A game over a temporary framework and app folders. Nothing in `gdir` or the data folder exists until a test adds it.
    struct Rig {
        let box: FrameworkBox
        let fw: URL
        let gdir: URL
        let data: URL
        var game: LaunchableGame

        init(environment: [String: String] = [:], cloud: URL? = nil) throws {
            box = try FrameworkBox()
            fw = try box.makeFramework()
            gdir = box.documents.appendingPathComponent("games/\(Fixtures.orbit)", isDirectory: true)
            data = box.root.appendingPathComponent("data", isDirectory: true)
            try box.makeFolder(data)
            let entry = try #require(GameCatalogue.scan(root: box.frameworks).first)
            game = LaunchableGame(titleID: entry.id, name: entry.title, manifest: try #require(entry.manifest), directory: fw, frameworkURL: fw,
                                  dataURL: data, appFolder: gdir, environment: environment, cloudSavesURL: cloud)
        }
        func plan(envFile: String? = nil) -> EngineLaunchPlan {
            EngineLaunchPlan.make(game: game, appResources: box.resources, documents: box.documents, envFileText: envFile)
        }
    }

    @Test func frameworkBuildEnvironmentReachesTheHostAndDocumentsCanOverrideIt() throws {
        let rig = try Rig()
        try rig.box.write("DM_SHOW_FPS=1\n", to: rig.fw.appendingPathComponent("dm/env.txt"))
        #expect(rig.plan().environment["DM_SHOW_FPS"] == "1")
        #expect(rig.plan().environment["DM_ENV_FILE_KEYS"] == "DM_SHOW_FPS")
        #expect(rig.plan(envFile: "DM_SHOW_FPS=0\n").environment["DM_SHOW_FPS"] == "0")
        try rig.box.write("DM_SHOW_FPS=0\n", to: rig.gdir.appendingPathComponent("env.txt"))
        #expect(rig.plan().environment["DM_SHOW_FPS"] == "0")
        let another = try Rig()
        #expect(another.plan().environment["DM_SHOW_FPS"] == nil)
    }

    @Test func codeVariantRequiresItsSettingsAndDataBeforeOtherOverrides() throws {
        let rig = try Rig(environment: ["DM_FPS_TARGET": "30", "DM_FRAMEGEN": "1", "DM_ROMFS_OVERLAY": "/extra"])
        let variant = rig.fw.appendingPathComponent("dm/variant")
        try rig.box.write("DM_FPS_TARGET=0\nDM_PRESENT_INTERVAL=display\nDM_PRESENT_HZ=60\nDM_FRAMEGEN=0\n",
                          to: variant.appendingPathComponent("env.txt"))
        try rig.box.write("data", to: variant.appendingPathComponent("romfs/Pack/fixture"))
        try rig.box.write("DM_LANG=zh-Hans\nDM_PRESENT_INTERVAL=game\n", to: rig.gdir.appendingPathComponent("env.txt"))
        let plan = rig.plan(envFile: "DM_PRESENT_HZ=30\n")
        try plan.createFolders()
        let env = plan.environment
        #expect(env["DM_LANG"] == "zh-Hans")
        #expect(env["DM_FPS_TARGET"] == "0")
        #expect(env["DM_FRAMEGEN"] == "0")
        #expect(env["DM_PRESENT_INTERVAL"] == "display")
        #expect(env["DM_PRESENT_HZ"] == "60")
        #expect(env["DM_ROMFS_OVERLAY"] == variant.path + "/romfs:/extra")
        let locked = (env["DM_ENV_FILE_KEYS"] ?? "").split(separator: " ").map(String.init)
        for key in ["DM_FPS_TARGET", "DM_PRESENT_INTERVAL", "DM_PRESENT_HZ", "DM_FRAMEGEN"] {
            #expect(locked.filter { $0 == key }.count == 1)
        }
    }

    @Test func codeVariantPrecedesDiscoveredModsAndStaysLocalToItsFramework() throws {
        let rig = try Rig()
        let variant = rig.fw.appendingPathComponent("dm/variant")
        try rig.box.write("DM_PRESENT_INTERVAL=display\nDM_SAVE=/other-save\nDM_PROFILE=/other-profile\n",
                          to: variant.appendingPathComponent("env.txt"))
        try rig.box.write("data", to: variant.appendingPathComponent("romfs/fixture"))
        let env = rig.plan().environment
        #expect(env["DM_SAVE"] == rig.gdir.path + "/save")
        #expect(env["DM_PROFILE"] == rig.fw.path + "/profile.tsv")
        #expect(env["DM_ROMFS_OVERLAY"] == variant.path + "/romfs")
        let mod = rig.gdir.appendingPathComponent("mods/Extra/romfs")
        try rig.box.write("data", to: mod.appendingPathComponent("other"))
        #expect(rig.plan().environment["DM_ROMFS_OVERLAY"] == variant.path + "/romfs:" + mod.path)
        let stock = try Rig()
        #expect(stock.plan().environment["DM_ROMFS_OVERLAY"] == nil)
        #expect(stock.plan().environment["DM_PRESENT_INTERVAL"] == nil)
    }

    @Test(arguments: ["no-env", "no-data", "empty-env", "paths-only", "file-as-directory"])
    func incompleteCodeVariantStopsBeforeCreatingSaveFolders(_ fault: String) throws {
        let rig = try Rig()
        let variant = rig.fw.appendingPathComponent("dm/variant")
        if fault != "no-env" {
            let settings = switch fault {
            case "empty-env": "# none\n"
            case "paths-only": "DM_SAVE=/other-save\n"
            default: "DM_PRESENT_INTERVAL=display\n"
            }
            try rig.box.write(settings, to: variant.appendingPathComponent("env.txt"))
        }
        if fault == "file-as-directory" {
            try rig.box.write("bad", to: variant.appendingPathComponent("romfs"))
        } else if fault != "no-data" {
            try rig.box.makeFolder(variant.appendingPathComponent("romfs"))
        }
        let plan = rig.plan()
        #expect(throws: GameProblem.self) { try plan.createFolders() }
        #expect(!FileManager.default.fileExists(atPath: rig.gdir.appendingPathComponent("save").path))
    }

    @Test func defaultsPointIntoTheFramework() throws {
        let rig = try Rig()
        let env = rig.plan().environment
        #expect(env["DM_PROFILE"] == rig.fw.path + "/profile.tsv")
        #expect(env["DM_NVN_SHMAP"] == rig.fw.path + "/dm/shader_map.tsv")
        #expect(env["DM_MSL_DIR"] == rig.fw.path + "/msl")
        #expect(env["DM_PSO_BUNDLE"] == nil && env["DM_AOC_DIR"] == nil && env["DM_ROMFS"] == nil && env["DM_SAVE_SYNC"] == nil)
        #expect(env["DM_SAVE"] == rig.gdir.path + "/save" && env["DM_TEMP"] == rig.gdir.path + "/temp")
        #expect(env["DM_CHEATS"] == rig.gdir.path + "/cheats")
        #expect(env["DM_FONT_DIR"] == rig.box.resources.path + "/dm/font")
        #expect(env["DM_LAUNCHER"] == "0")
        #expect(env["DM_ENV_FILE_KEYS"] == "")
    }

    @Test func perGameFilesWinWhenPresent() throws {
        let rig = try Rig()
        try rig.box.write("x", to: rig.gdir.appendingPathComponent("profile.tsv"))
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("msl"))
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("pso"))
        try rig.box.makeFolder(rig.fw.appendingPathComponent("pso"))
        let env = rig.plan().environment
        #expect(env["DM_PROFILE"] == rig.gdir.path + "/profile.tsv")
        #expect(env["DM_MSL_DIR"] == rig.gdir.path + "/msl")
        #expect(env["DM_PSO_BUNDLE"] == rig.gdir.path + "/pso")
    }

    @Test func psoFallsBackToTheFramework() throws {
        let rig = try Rig()
        try rig.box.makeFolder(rig.fw.appendingPathComponent("pso"))
        #expect(rig.plan().environment["DM_PSO_BUNDLE"] == rig.fw.path + "/pso")
    }

    @Test(arguments: [false, true]) func sharedEnvCanDisableADiscoveredPipelineArchive(perGameArchive: Bool) throws {
        let rig = try Rig()
        try rig.box.makeFolder(rig.fw.appendingPathComponent("pso"))
        if perGameArchive { try rig.box.makeFolder(rig.gdir.appendingPathComponent("pso")) }
        let env = rig.plan(envFile: "DM_PSO_BUNDLE=off\n").environment
        #expect(env["DM_PSO_BUNDLE"] == "off")
        #expect(env["DM_ENV_FILE_KEYS"] == "DM_PSO_BUNDLE")
    }

    @Test func gameArchiveOverrideWinsOverSharedFileAndStaysWithItsGame() throws {
        let rig = try Rig()
        try rig.box.makeFolder(rig.fw.appendingPathComponent("pso"))
        try rig.box.write("DM_PSO_BUNDLE=off\n", to: rig.gdir.appendingPathComponent("env.txt"))
        let env = rig.plan(envFile: "DM_PSO_BUNDLE=/shared/archive\n").environment
        #expect(env["DM_PSO_BUNDLE"] == "off")
        #expect(env["DM_ENV_FILE_KEYS"] == "DM_PSO_BUNDLE")
        var other = rig.game
        other.appFolder = rig.box.documents.appendingPathComponent("games/0100000000000000")
        let otherPlan = EngineLaunchPlan.make(game: other, appResources: rig.box.resources, documents: rig.box.documents, envFileText: nil)
        #expect(otherPlan.environment["DM_PSO_BUNDLE"] == rig.fw.path + "/pso")
        #expect(otherPlan.environment["DM_ENV_FILE_KEYS"] == "")
    }

    @Test func explicitLaunchArchiveWinsOverEnvFilesAndDiscoveredArchives() throws {
        let rig = try Rig(environment: ["DM_PSO_BUNDLE": "/launch/archive"])
        try rig.box.makeFolder(rig.fw.appendingPathComponent("pso"))
        try rig.box.write("DM_PSO_BUNDLE=off\n", to: rig.gdir.appendingPathComponent("env.txt"))
        let env = rig.plan(envFile: "DM_PSO_BUNDLE=/shared/archive\n").environment
        #expect(env["DM_PSO_BUNDLE"] == "/launch/archive")
        #expect(env["DM_ENV_FILE_KEYS"] == "")
    }

    @Test func romfsImageIsMatchedCaseInsensitively() throws {
        let rig = try Rig()
        try rig.box.write("x", to: rig.data.appendingPathComponent("Romfs.IMG"))
        try rig.box.write("", to: rig.data.appendingPathComponent("fixture.marker"))
        let found = try #require(rig.plan().environment["DM_ROMFS"])
        #expect(found.lowercased() == rig.data.path.lowercased() + "/romfs.img", "the image wins over the marker in the same folder")
    }

    @Test func emptyImageFallsThroughToTheTree() throws {
        let rig = try Rig()
        try rig.box.write("", to: rig.data.appendingPathComponent("romfs.img"))
        try rig.box.write("", to: rig.data.appendingPathComponent("romfs/fixture.marker"))
        #expect(rig.plan().environment["DM_ROMFS"] == rig.data.path + "/romfs")
    }

    @Test func dataFolderItselfWithTheMarker() throws {
        let rig = try Rig()
        #expect(rig.plan().environment["DM_ROMFS"] == nil)
        try rig.box.write("", to: rig.data.appendingPathComponent("fixture.marker"))
        #expect(rig.plan().environment["DM_ROMFS"] == rig.data.path)
    }

    @Test func aocFromDataThenFromTheAppFolder() throws {
        let rig = try Rig()
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("aoc"))
        #expect(rig.plan().environment["DM_AOC_DIR"] == rig.gdir.path + "/aoc")
        try rig.box.makeFolder(rig.data.appendingPathComponent("aoc"))
        #expect(rig.plan().environment["DM_AOC_DIR"] == rig.data.path + "/aoc")
    }

    @Test func settingsAndCloudFolderAreSet() throws {
        let cloud = URL(fileURLWithPath: "/tmp/cloud-saves/", isDirectory: true)
        let rig = try Rig(environment: ["DM_LANG": "de", "DM_SHOW_FPS": "1"], cloud: cloud)
        let env = rig.plan().environment
        #expect(env["DM_LANG"] == "de" && env["DM_SHOW_FPS"] == "1")
        #expect(env["DM_SAVE_SYNC"] == "/tmp/cloud-saves")
    }

    @Test func envFileParsing() {
        let text = "# comment\n\n  DM_A=1  \nnoequals\n=novalue\nDM_B=x=y\r\n  # indented comment\nDM_C=\n"
        let pairs = EngineLaunchPlan.parseEnvFile(text)
        #expect(pairs.map(\.key) == ["DM_A", "DM_B", "DM_C"])
        #expect(pairs.map(\.value) == ["1", "x=y", ""])
        #expect(EngineLaunchPlan.parseEnvFile("").isEmpty)
    }

    @Test func envFileNeverOverridesAndListsItsKeys() throws {
        let rig = try Rig(environment: ["DM_LANG": "de"])
        let env = rig.plan(envFile: "DM_LANG=fr\nDM_SAVE=/elsewhere\nDM_LAUNCHER=1\nDM_TRACE=2\nDM_OTHER=3\n").environment
        #expect(env["DM_LANG"] == "de" && env["DM_SAVE"] == rig.gdir.path + "/save" && env["DM_LAUNCHER"] == "0")
        #expect(env["DM_TRACE"] == "2" && env["DM_OTHER"] == "3")
        #expect(env["DM_ENV_FILE_KEYS"] == "DM_TRACE DM_OTHER")
    }

    /// #557: a mod's `DM_ROMFS_OVERLAY` in the shared file reached every game. The game's own file stays with the game.
    @Test func gameEnvFileWinsOverTheSharedOneAndIsReadFromTheGamesFolder() throws {
        let rig = try Rig(environment: ["DM_LANG": "de"])
        try FileManager.default.createDirectory(at: rig.gdir, withIntermediateDirectories: true)
        try "# this game\nDM_ROMFS_OVERLAY=/mods/orbit\nDM_TRACE=9\nDM_LANG=fr\nDM_SAVE=/elsewhere\n".write(to: rig.gdir.appendingPathComponent("env.txt"), atomically: true, encoding: .utf8)
        let env = rig.plan(envFile: "DM_ROMFS_OVERLAY=/mods/other\nDM_TRACE=1\nDM_OTHER=3\n").environment
        #expect(env["DM_ROMFS_OVERLAY"] == "/mods/orbit")
        #expect(env["DM_TRACE"] == "9")
        #expect(env["DM_OTHER"] == "3", "the shared file still applies to what the game's file does not set")
        #expect(env["DM_LANG"] == "de" && env["DM_SAVE"] == rig.gdir.path + "/save", "the launch environment wins over both files")
        #expect(env["DM_ENV_FILE_KEYS"] == "DM_ROMFS_OVERLAY DM_TRACE DM_OTHER")
    }

    @Test func anotherGameDoesNotSeeTheFirstGamesEnvFile() throws {
        let rig = try Rig()
        try FileManager.default.createDirectory(at: rig.gdir, withIntermediateDirectories: true)
        try "DM_ROMFS_OVERLAY=/mods/orbit\n".write(to: rig.gdir.appendingPathComponent("env.txt"), atomically: true, encoding: .utf8)
        var other = rig.game
        other.appFolder = rig.box.documents.appendingPathComponent("games/0100000000000000", isDirectory: true)
        let env = EngineLaunchPlan.make(game: other, appResources: rig.box.resources, documents: rig.box.documents, envFileText: nil).environment
        #expect(env["DM_ROMFS_OVERLAY"] == nil)
        #expect(env["DM_ENV_FILE_KEYS"] == "")
    }

    @Test func withoutAGameEnvFileOnlyTheSharedOneApplies() throws {
        let rig = try Rig()
        let env = rig.plan(envFile: "DM_TRACE=1\n").environment
        #expect(env["DM_TRACE"] == "1" && env["DM_ENV_FILE_KEYS"] == "DM_TRACE")
    }

    // MARK: the game's mods folder (#557)

    @Test func modsFolderSetsTheOverlayOnlyWhenItExistsAndHoldsAUsableMod() throws {
        let rig = try Rig()
        #expect(rig.plan().environment["DM_ROMFS_OVERLAY"] == nil)
        let mods = rig.gdir.appendingPathComponent("mods")
        try rig.box.makeFolder(mods)
        #expect(rig.plan().environment["DM_ROMFS_OVERLAY"] == nil, "an empty mods folder")
        try rig.box.makeFolder(mods.appendingPathComponent("code/exefs"))
        try rig.box.makeFolder(mods.appendingPathComponent(".hidden/romfs"))
        try rig.box.write("x", to: mods.appendingPathComponent("loose-file.txt"))
        #expect(rig.plan().environment["DM_ROMFS_OVERLAY"] == nil, "code only, hidden and plain files do not count")
        try rig.box.makeFolder(mods.appendingPathComponent("b/romfs"))
        try rig.box.makeFolder(mods.appendingPathComponent("a/atmosphere/contents/\(Fixtures.orbit)/romfs"))
        try rig.box.write("x", to: mods.appendingPathComponent("c/data.bin"))
        let env = rig.plan().environment
        #expect(env["DM_ROMFS_OVERLAY"] == [mods.path + "/a/atmosphere/contents/\(Fixtures.orbit)/romfs", mods.path + "/b/romfs", mods.path + "/c"].joined(separator: ":"))
        #expect(env["DM_ENV_FILE_KEYS"] == "", "the mods folder is not an env file")
    }

    @Test func modsOfOneGameDoNotReachAnother() throws {
        let rig = try Rig()
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("mods/m/romfs"))
        var other = rig.game
        other.appFolder = rig.box.documents.appendingPathComponent("games/0100000000000000", isDirectory: true)
        let env = EngineLaunchPlan.make(game: other, appResources: rig.box.resources, documents: rig.box.documents, envFileText: nil).environment
        #expect(env["DM_ROMFS_OVERLAY"] == nil)
        #expect(rig.plan().environment["DM_ROMFS_OVERLAY"] == rig.gdir.path + "/mods/m/romfs")
    }

    @Test func overlayPrecedenceIsLaunchEnvironmentThenGameEnvFileThenModsThenSharedFile() throws {
        let shared = "DM_ROMFS_OVERLAY=/shared\n"
        // mods beat the shared file
        var rig = try Rig()
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("mods/m/romfs"))
        #expect(rig.plan(envFile: shared).environment["DM_ROMFS_OVERLAY"] == rig.gdir.path + "/mods/m/romfs")
        #expect(rig.plan(envFile: shared).environment["DM_ENV_FILE_KEYS"] == "")
        // the game's env file beats the mods folder
        try rig.box.write("DM_ROMFS_OVERLAY=/own\n", to: rig.gdir.appendingPathComponent("env.txt"))
        #expect(rig.plan(envFile: shared).environment["DM_ROMFS_OVERLAY"] == "/own")
        // the launch environment beats the game's env file
        rig = try Rig(environment: ["DM_ROMFS_OVERLAY": "/launch"])
        try rig.box.makeFolder(rig.gdir.appendingPathComponent("mods/m/romfs"))
        try rig.box.write("DM_ROMFS_OVERLAY=/own\n", to: rig.gdir.appendingPathComponent("env.txt"))
        #expect(rig.plan(envFile: shared).environment["DM_ROMFS_OVERLAY"] == "/launch")
        // without a mods folder the shared file still applies
        let plain = try Rig()
        #expect(plain.plan(envFile: shared).environment["DM_ROMFS_OVERLAY"] == "/shared")
    }

    @Test func argumentsExecutableAndLocations() throws {
        let rig = try Rig()
        let plan = rig.plan()
        #expect(plan.arguments == ["dmhost", rig.fw.path + "/dm", "main", "sdk"])
        #expect(plan.frameworkExecutable.path == rig.fw.path + "/DmGame")
        #expect(plan.imageMarker == "dmgame_image_marker")
        #expect(plan.logURL.path == rig.box.documents.path + "/log.txt")
        #expect(plan.workingDirectory.path == rig.box.documents.path)
        #expect(plan.foldersToCreate.map(\.path) == [rig.gdir.path + "/save", rig.gdir.path + "/temp"])
    }

    @Test func makingThePlanCreatesNothingButCreateFoldersDoes() throws {
        let rig = try Rig()
        let plan = rig.plan()
        #expect(!FileManager.default.fileExists(atPath: rig.gdir.path))
        try plan.createFolders()
        for url in plan.foldersToCreate { #expect(FileManager.default.fileExists(atPath: url.path)) }
        #expect(!FileManager.default.fileExists(atPath: rig.gdir.path + "/cheats"))
        try plan.createFolders()
    }

    @Test func audioMixPrecedenceIsGameThenShellThenBuiltIn() throws {
        // Built-in default is off (DM_AUDIO_MIX unset) when neither game nor shell sets it.
        let builtIn = try Rig()
        #expect(builtIn.plan().environment["DM_AUDIO_MIX"] == nil)

        // Shell default turns DM_AUDIO_MIX on when the game leaves it unset, and beats shared env.txt.
        var shellOnly = try Rig()
        shellOnly.game.shellEnvironment = ["DM_AUDIO_MIX": "1"]
        #expect(shellOnly.plan().environment["DM_AUDIO_MIX"] == "1")
        #expect(shellOnly.plan(envFile: "DM_AUDIO_MIX=0\n").environment["DM_AUDIO_MIX"] == "1")

        // Game env.txt "0" overrides shell "1" via both shellEnvironment and shellFallbackKeys.
        try shellOnly.box.write("DM_AUDIO_MIX=0\n", to: shellOnly.gdir.appendingPathComponent("env.txt"))
        #expect(shellOnly.plan().environment["DM_AUDIO_MIX"] == "0")

        var fallbackGame = try Rig(environment: ["DM_AUDIO_MIX": "1"])
        fallbackGame.game.shellFallbackKeys = ["DM_AUDIO_MIX"]
        try fallbackGame.box.write("DM_AUDIO_MIX=0\n", to: fallbackGame.gdir.appendingPathComponent("env.txt"))
        #expect(fallbackGame.plan().environment["DM_AUDIO_MIX"] == "0")

        // Game env.txt "1" overrides shell off.
        let gameOn = try Rig()
        try gameOn.box.write("DM_AUDIO_MIX=1\n", to: gameOn.gdir.appendingPathComponent("env.txt"))
        #expect(gameOn.plan().environment["DM_AUDIO_MIX"] == "1")

        // Explicit per-game choice in game.environment wins over game env.txt and shell default.
        var explicitGame = try Rig(environment: ["DM_AUDIO_MIX": "0"])
        explicitGame.game.shellEnvironment = ["DM_AUDIO_MIX": "1"]
        try explicitGame.box.write("DM_AUDIO_MIX=1\n", to: explicitGame.gdir.appendingPathComponent("env.txt"))
        #expect(explicitGame.plan().environment["DM_AUDIO_MIX"] == "0")
    }

    @Test func defaultGameEnvTemplateIsCommentedAndCreateFoldersIsNonDestructive() throws {
        let template = EngineLaunchPlan.defaultGameEnvTemplate(title: "Orbit\nFixture", titleID: Fixtures.orbit)
        #expect(EngineLaunchPlan.parseEnvFile(template).isEmpty)
        for key in [
            "DM_LANG", "DM_SHOW_FPS", "DM_METAL_HUD", "DM_FPS_TARGET", "DM_OPMODE",
            "DM_NETWORK", "DM_PRESENT_UPSCALE", "DM_RENDER_SCALE", "DM_AUDIO_MIX", "DM_RUMBLE",
            "DM_MOTION", "DM_MOTION_AXES", "DM_MOTION_ACC_SIGN", "DM_MOTION_GAIN"
        ] {
            #expect(template.contains("# \(key)="), "Expected commented template line for \(key)")
        }
        for invalidKey in ["DM_RES_SCALE", "DM_UPSCALE", "DM_DOCKED", "DM_MOTION_HID"] {
            #expect(!template.contains(invalidKey), "Unexpected key in the iOS template \(invalidKey)")
        }

        let rig = try Rig()
        let envURL = rig.gdir.appendingPathComponent("env.txt")
        let plan = rig.plan()
        try plan.createFolders()
        let seeded = try String(contentsOf: envURL, encoding: .utf8)
        #expect(EngineLaunchPlan.parseEnvFile(seeded).isEmpty)
        #expect(seeded.contains(Fixtures.orbit))

        let custom = "DM_SHOW_FPS=1\n"
        try custom.write(to: envURL, atomically: true, encoding: .utf8)
        try plan.createFolders()
        #expect(try String(contentsOf: envURL, encoding: .utf8) == custom)
    }

    @Test func controlNacpInjectionAndPrecedence() throws {
        // Absent everywhere (or only a directory at that path): DM_CONTROL_NACP stays unset.
        let emptyRig = try Rig()
        #expect(emptyRig.plan().environment["DM_CONTROL_NACP"] == nil)
        try emptyRig.box.makeFolder(emptyRig.fw.appendingPathComponent("dm/control.nacp"))
        #expect(emptyRig.plan().environment["DM_CONTROL_NACP"] == nil)

        // Multi-program fallback (<framework>/dm/p0/control.nacp) when single-program dm/control.nacp is absent.
        let multiRig = try Rig()
        let multiNacp = multiRig.fw.appendingPathComponent("dm/p0/control.nacp")
        try multiRig.box.write("p0-nacp", to: multiNacp)
        #expect(multiRig.plan().environment["DM_CONTROL_NACP"] == multiNacp.path)

        // Single-program <framework>/dm/control.nacp beats p0 fallback and sets DM_CONTROL_NACP.
        let fwNacp = multiRig.fw.appendingPathComponent("dm/control.nacp")
        try multiRig.box.write("fw-nacp", to: fwNacp)
        #expect(multiRig.plan().environment["DM_CONTROL_NACP"] == fwNacp.path)

        // <gameDirectory>/control.nacp wins over <framework>/dm/control.nacp.
        let gameNacp = multiRig.gdir.appendingPathComponent("control.nacp")
        try multiRig.box.write("game-nacp", to: gameNacp)
        #expect(multiRig.plan().environment["DM_CONTROL_NACP"] == gameNacp.path)

        // Explicit env.txt overrides (shared, per-game, and framework dm/env.txt) are preserved.
        let sharedEnv = multiRig.plan(envFile: "DM_CONTROL_NACP=/shared/control.nacp\n").environment
        #expect(sharedEnv["DM_CONTROL_NACP"] == "/shared/control.nacp")
        #expect(sharedEnv["DM_ENV_FILE_KEYS"] == "DM_CONTROL_NACP")

        try multiRig.box.write("DM_CONTROL_NACP=/own/control.nacp\n", to: multiRig.gdir.appendingPathComponent("env.txt"))
        #expect(multiRig.plan(envFile: "DM_CONTROL_NACP=/shared/control.nacp\n").environment["DM_CONTROL_NACP"] == "/own/control.nacp")

        let fwEnvRig = try Rig()
        try fwEnvRig.box.write("fw-nacp", to: fwEnvRig.fw.appendingPathComponent("dm/control.nacp"))
        try fwEnvRig.box.write("DM_CONTROL_NACP=/fw/control.nacp\n", to: fwEnvRig.fw.appendingPathComponent("dm/env.txt"))
        let fwEnv = fwEnvRig.plan().environment
        #expect(fwEnv["DM_CONTROL_NACP"] == "/fw/control.nacp")
        #expect(fwEnv["DM_ENV_FILE_KEYS"] == "DM_CONTROL_NACP")

        // Explicit launch environment wins over env files and discovered control.nacp.
        let launchRig = try Rig(environment: ["DM_CONTROL_NACP": "/launch/control.nacp"])
        try launchRig.box.write("fw-nacp", to: launchRig.fw.appendingPathComponent("dm/control.nacp"))
        try launchRig.box.write("DM_CONTROL_NACP=/own/control.nacp\n", to: launchRig.gdir.appendingPathComponent("env.txt"))
        let launchEnv = launchRig.plan(envFile: "DM_CONTROL_NACP=/shared/control.nacp\n").environment
        #expect(launchEnv["DM_CONTROL_NACP"] == "/launch/control.nacp")
        #expect(launchEnv["DM_ENV_FILE_KEYS"] == "")
    }
}
