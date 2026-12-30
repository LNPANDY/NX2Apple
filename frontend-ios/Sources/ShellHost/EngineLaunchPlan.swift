import Foundation

/// What the shell app's real launcher applies to start one game's engine: the environment (set with overwrite, before
/// the engine reads anything), the `dm_main` arguments and the framework to load. Computed from a `LaunchableGame` and
/// the app's locations, mirroring `boot_env()` in `dm/ios/Sources/main.m` and the table in `docs/launcher-c-plan.md`
/// ("Environment at game start"). Pure: the only side effect is `createFolders()`, called explicitly.
public struct EngineLaunchPlan: Equatable, Sendable {
    /// Set with overwrite, before the engine reads anything.
    public var environment: [String: String]
    /// `dm_main` argv: `["dmhost", "<framework>/dm", <manifest modules...>]`.
    public var arguments: [String]
    /// `<framework>/<manifest.framework_executable>`.
    public var frameworkExecutable: URL
    /// `manifest.image_marker`: the symbol or section that tells the loader which image is the game's.
    public var imageMarker: String
    /// `Documents/log.txt`, the engine log the per-game app also writes.
    public var logURL: URL
    /// `Documents`.
    public var workingDirectory: URL
    /// The save and temp folders.
    public var foldersToCreate: [URL]
    /// `Documents/games/<title ID>/`: where per-game `save/`, `temp/`, and `env.txt` live.
    public var gameDirectory: URL
    /// Display title for generating a readable `env.txt` header when missing.
    public var gameTitle: String
    /// Game title ID used to seed bundled cheats before launching.
    public var titleID: String
    /// Embedded or hot-pushed `DmGame*.framework` URL used for bundled cheat seeding.
    public var frameworkURL: URL?
    private var incompleteVariant = false

    public init(environment: [String: String], arguments: [String], frameworkExecutable: URL, imageMarker: String,
                logURL: URL, workingDirectory: URL, foldersToCreate: [URL],
                gameDirectory: URL? = nil, gameTitle: String = "",
                titleID: String = "", frameworkURL: URL? = nil) {
        self.environment = environment
        self.arguments = arguments
        self.frameworkExecutable = frameworkExecutable
        self.imageMarker = imageMarker
        self.logURL = logURL
        self.workingDirectory = workingDirectory
        self.foldersToCreate = foldersToCreate
        self.gameDirectory = gameDirectory ?? foldersToCreate.first?.deletingLastPathComponent() ?? workingDirectory
        self.gameTitle = gameTitle
        self.titleID = titleID
        self.frameworkURL = frameworkURL
    }

    /// `envFileText` is the shared `Documents/env.txt`. `gameEnvFileText` is the game's own `Documents/games/<title ID>/env.txt`
    /// (#557), read from `game.appFolder` when it is nil. The precedence order is: explicit UI settings (and launch paths),
    /// per-game `env.txt`, shell defaults, game `mods/` folder, shared `Documents/env.txt`, framework `dm/env.txt`, and finally
    /// untouched built-in profile defaults. The framework file carries build-time defaults such as CPU BC decoding for older
    /// GPUs (#719). A code variant requires its own settings and first RomFS layer ahead of all these choices.
    /// Automatic `DM_PSO_BUNDLE` discovery is a fallback after all env files, so an explicit archive path or `off`
    /// can override it.
    public static func make(game: LaunchableGame, appResources: URL, documents: URL, envFileText: String?, gameEnvFileText: String? = nil,
                            fileManager fm: FileManager = .default) -> EngineLaunchPlan {
        let manifest = game.manifest, fw = game.frameworkURL, gdir = game.appFolder
        func isDirectory(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        func isRegularFile(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
        var env: [String: String] = [:]
        var fromFile: [String] = []
        let inGameEditable = Set(ShellInGameMenu.allowedEnvs)
        let ownText = gameEnvFileText ?? fm.contents(atPath: gdir.appendingPathComponent("env.txt").path).flatMap { String(data: $0, encoding: .utf8) }
        let ownEntries = parseEnvFile(ownText ?? "")
        let sharedEntries = parseEnvFile(envFileText ?? "")
        let explicitKeys = Set(ownEntries.map(\.key))
            .union(sharedEntries.map(\.key))
            .union(game.environment.keys.filter { !game.shellFallbackKeys.contains($0) && !game.builtInDefaultKeys.contains($0) })

        let perGameProfile = gdir.appendingPathComponent("profile.tsv")
        env["DM_PROFILE"] = (fm.fileExists(atPath: perGameProfile.path) ? perGameProfile : fw.appendingPathComponent(manifest.profile)).path
        if let romfs = game.romfsURL ?? DataLocator.romfs(in: game.dataURL, manifest: manifest, fm)?.romfs {
            env["DM_ROMFS"] = romfs.path
        }
        let save = gdir.appendingPathComponent("save", isDirectory: true), temp = gdir.appendingPathComponent("temp", isDirectory: true)
        env["DM_SAVE"] = save.path
        env["DM_TEMP"] = temp.path
        env["DM_NVN_SHMAP"] = fw.appendingPathComponent(manifest.shaderMap).path
        func isUsableOverrideDirectory(_ url: URL) -> Bool {
            guard ExternalShaders.isUsableOverride(at: url, fileManager: fm) else { return false }
            // An empty folder is accepted as a player test override (EngineLaunchPlanTests:58).
            let entries = (try? fm.contentsOfDirectory(atPath: url.path))?
                .filter { !ExternalShaders.isIncompleteEntry($0) && !$0.hasPrefix(".") } ?? []
            if entries.isEmpty { return true }
            // If the folder is non-empty, ensure it matches the game's expected chain or graphics API.
            let expectedChain = manifest.chain
            let explicitAPI = manifest.gfxAPI.flatMap { $0.isEmpty ? nil : $0 }
            let expectedAPI: String?
            if let explicitAPI {
                expectedAPI = explicitAPI
            } else if expectedChain.hasPrefix("b-") {
                expectedAPI = "nvn"
            } else {
                expectedAPI = nil
            }
            func matchesChainOrAPI(in root: URL) -> Bool {
                switch expectedAPI {
                case "vulkan":
                    return ExternalShaders.hasCompleteTree(at: root.appendingPathComponent("vk", isDirectory: true), fileManager: fm)
                case "gl":
                    return ExternalShaders.hasCompleteTree(at: root.appendingPathComponent("gl", isDirectory: true), fileManager: fm)
                default:
                    if !expectedChain.isEmpty {
                        let chainDir = root.appendingPathComponent(expectedChain, isDirectory: true)
                        let chainImg = root.appendingPathComponent(expectedChain + ".img")
                        if ExternalShaders.hasCompleteTree(at: chainDir, fileManager: fm) || fm.fileExists(atPath: chainImg.path) {
                            return true
                        }
                        if explicitAPI == nil {
                            if ExternalShaders.hasCompleteTree(at: root.appendingPathComponent("vk", isDirectory: true), fileManager: fm)
                                || ExternalShaders.hasCompleteTree(at: root.appendingPathComponent("gl", isDirectory: true), fileManager: fm) {
                                return true
                            }
                        }
                        return false
                    }
                    return true
                }
            }
            if matchesChainOrAPI(in: url) { return true }
            for name in entries where name.count >= 2 && name.hasPrefix("p") && name.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) {
                let progRoot = url.appendingPathComponent(name, isDirectory: true)
                if matchesChainOrAPI(in: progRoot) { return true }
            }
            return false
        }

        let ownMSL = gdir.appendingPathComponent("msl", isDirectory: true)
        let dataMSL = game.dataURL.appendingPathComponent("msl", isDirectory: true)
        let fwMSL = fw.appendingPathComponent("msl", isDirectory: true)
        let resolvedMSL: URL?
        if game.usesEmbeddedShaderTrailer {
            resolvedMSL = nil
        } else if isUsableOverrideDirectory(ownMSL) {
            resolvedMSL = ownMSL
        } else if isUsableOverrideDirectory(dataMSL) {
            resolvedMSL = dataMSL
        } else if let shaderURL = game.shaderResourcesURL {
            resolvedMSL = shaderURL
        } else if isDirectory(fwMSL) {
            resolvedMSL = fwMSL
        } else {
            resolvedMSL = fwMSL
        }
        if let resolvedMSL, !game.builtInDefaultKeys.contains("DM_MSL_DIR") {
            env["DM_MSL_DIR"] = resolvedMSL.path
        }
        let ownPSO = gdir.appendingPathComponent("pso", isDirectory: true), fwPSO = fw.appendingPathComponent("pso", isDirectory: true)
        let dataAOC = game.dataURL.appendingPathComponent("aoc", isDirectory: true), ownAOC = gdir.appendingPathComponent("aoc", isDirectory: true)
        if isDirectory(dataAOC) { env["DM_AOC_DIR"] = dataAOC.path } else if isDirectory(ownAOC) { env["DM_AOC_DIR"] = ownAOC.path }
        env["DM_CHEATS"] = gdir.appendingPathComponent("cheats", isDirectory: true).path
        env["DM_FONT_DIR"] = appResources.appendingPathComponent("dm/font", isDirectory: true).path
        if let cloud = game.cloudSavesURL { env["DM_SAVE_SYNC"] = cloud.path }
        // The shell already showed its own settings, the per-game launcher screen stays out of the way.
        env["DM_LAUNCHER"] = "0"
        let shellOwnedKeys = env.keys
        let deferredKeys = game.shellFallbackKeys.union(game.builtInDefaultKeys)
        for (key, value) in game.environment where !deferredKeys.contains(key) { env[key] = value }

        func apply(_ text: String?, lockInGame: Bool) {
            for (key, value) in parseEnvFile(text ?? "") where env[key] == nil {
                env[key] = value
                if lockInGame || !inGameEditable.contains(key) {
                    fromFile.append(key)
                }
            }
        }
        apply(ownText, lockInGame: false)
        for key in game.shellFallbackKeys where env[key] == nil {
            if let value = game.environment[key] { env[key] = value }
        }
        let pairedPortraitOverrides: [(landscape: String, portrait: String)] = [
            ("DM_TOUCH_SIZE", "DM_TOUCH_SIZE_PORTRAIT"),
            ("DM_TOUCH_STICK", "DM_TOUCH_STICK_PORTRAIT"),
            ("DM_PROF_PAD_LAYOUT", "DM_PAD_LAYOUT_PORTRAIT"),
        ]
        for (key, value) in game.shellEnvironment where env[key] == nil {
            if let pair = pairedPortraitOverrides.first(where: { $0.portrait == key }),
               explicitKeys.contains(pair.landscape),
               !explicitKeys.contains(pair.portrait) {
                continue
            }
            env[key] = value
        }
        if env["DM_ROMFS_OVERLAY"] == nil,
           let overlay = GameMods.overlay(in: gdir.appendingPathComponent("mods", isDirectory: true), titleID: game.titleID, fm) {
            env["DM_ROMFS_OVERLAY"] = overlay
        }
        apply(envFileText, lockInGame: true)
        apply(fm.contents(atPath: fw.appendingPathComponent("dm/env.txt").path).flatMap { String(data: $0, encoding: .utf8) }, lockInGame: true)
        for key in game.builtInDefaultKeys where env[key] == nil {
            if let value = game.environment[key] { env[key] = value }
        }
        if env["DM_MSL_DIR"] == nil, let resolvedMSL {
            env["DM_MSL_DIR"] = resolvedMSL.path
        }
        // Match boot_switches in the single-game app. Variant code depends on both its settings and its data.
        let variant = fw.appendingPathComponent("dm/variant")
        var incompleteVariant = false
        if fm.fileExists(atPath: variant.path) {
            let settings = fm.contents(atPath: variant.appendingPathComponent("env.txt").path)
            let entries = parseEnvFile(settings.flatMap { String(data: $0, encoding: .utf8) } ?? "")
                .filter { !shellOwnedKeys.contains($0.key) }
            let rom = variant.appendingPathComponent("romfs")
            if entries.isEmpty || !isDirectory(rom) {
                incompleteVariant = true
            } else {
                for (key, value) in entries {
                    env[key] = value
                    if !fromFile.contains(key) { fromFile.append(key) }
                }
                let other = env["DM_ROMFS_OVERLAY"] ?? ""
                env["DM_ROMFS_OVERLAY"] = other.isEmpty ? rom.path : rom.path + ":" + other
            }
        }
        env["DM_ENV_FILE_KEYS"] = fromFile.joined(separator: " ")
        if env["DM_PSO_BUNDLE"] == nil {
            if isDirectory(ownPSO) { env["DM_PSO_BUNDLE"] = ownPSO.path } else if isDirectory(fwPSO) { env["DM_PSO_BUNDLE"] = fwPSO.path }
        }
        if env["DM_CONTROL_NACP"] == nil {
            let controlCandidates = [
                gdir.appendingPathComponent("control.nacp"),
                fw.appendingPathComponent("dm/control.nacp"),
                fw.appendingPathComponent(manifest.shaderMap).deletingLastPathComponent().appendingPathComponent("control.nacp"),
                fw.appendingPathComponent("dm/p0/control.nacp"),
            ]
            if let control = controlCandidates.first(where: isRegularFile) {
                env["DM_CONTROL_NACP"] = control.path
            }
        }

        var plan = EngineLaunchPlan(
            environment: env,
            arguments: ["dmhost", fw.appendingPathComponent("dm", isDirectory: true).path] + manifest.modules,
            frameworkExecutable: fw.appendingPathComponent(manifest.frameworkExecutable),
            imageMarker: manifest.imageMarker,
            logURL: documents.appendingPathComponent("log.txt"),
            workingDirectory: documents,
            foldersToCreate: [save, temp],
            gameDirectory: gdir,
            gameTitle: game.name,
            titleID: game.titleID,
            frameworkURL: fw)
        plan.incompleteVariant = incompleteVariant
        return plan
    }

    /// Readable per-game `env.txt` template with every setting commented out by default so in-app settings remain unlocked.
    public static func defaultGameEnvTemplate(title: String, titleID: String) -> String {
        let safeTitle = title
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safeID = titleID
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let headerTitle = safeTitle.isEmpty ? safeID : "\(safeTitle) (\(safeID))"
        return [
            "# NX2Apple per-game environment overrides for \(headerTitle)",
            "# Remove the leading \"# \" on a line to set a per-game override.",
            "# Keys set here win over Documents/env.txt and built-in defaults, and sync with the in-app settings UI.",
            "#",
            "# Language code (default: en-US)",
            "# DM_LANG=en-US",
            "#",
            "# Frame-rate counter on screen (0 = off, 1 = on)",
            "# DM_SHOW_FPS=0",
            "#",
            "# Apple Metal performance HUD (0 = off, 1 = on)",
            "# DM_METAL_HUD=0",
            "#",
            "# Frame-rate cap (0 = game's own limit, 30, 60, 120)",
            "# DM_FPS_TARGET=60",
            "#",
            "# Operation mode (0 = handheld, 1 = console)",
            "# DM_OPMODE=0",
            "#",
            "# Network (off, lan, online)",
            "# DM_NETWORK=off",
            "#",
            "# Spatial upscaling for scaled pictures (off or metalfx)",
            "# DM_PRESENT_UPSCALE=off",
            "#",
            "# Fixed 3D render scale factor (0.5 to 1.0)",
            "# DM_RENDER_SCALE=1.0",
            "#",
            "# Audio mix mode (0 = exclusive, 1 = mix with other apps)",
            "# DM_AUDIO_MIX=0",
            "#",
            "# Controller rumble (0 = off, 1 = on)",
            "# DM_RUMBLE=1",
            "#",
            "# Live motion. Axes and acceleration sign apply only to GameController.",
            "# DM_MOTION=1",
            "# DM_MOTION_AXES=x,y,z",
            "# DM_MOTION_ACC_SIGN=1",
            "# DM_MOTION_GAIN=0.5",
            ""
        ].joined(separator: "\n")
    }

    /// Creates the save and temp folders (and their parents) when they are missing, and seeds a commented per-game `env.txt`
    /// only if one does not already exist. The temp folder is kept out of the backup, the save folder stays in it (`BackupExclusion`, #618).
    public func createFolders(fileManager fm: FileManager = .default) throws {
        // The launcher calls this before starting the engine. Never run variant code with stock data.
        if incompleteVariant { throw GameProblem(reason: ProblemCause.filesDamaged.message) }
        for url in foldersToCreate {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            if !GameDeletion.isSave(url.lastPathComponent) { BackupExclusion.exclude(url) }
        }
        try fm.createDirectory(at: gameDirectory, withIntermediateDirectories: true)
        let envURL = gameDirectory.appendingPathComponent("env.txt")
        if !fm.fileExists(atPath: envURL.path) {
            let template = Self.defaultGameEnvTemplate(title: gameTitle, titleID: gameDirectory.lastPathComponent)
            try Data(template.utf8).write(to: envURL, options: .atomic)
        }
        let resolvedTitleID = titleID.isEmpty ? gameDirectory.lastPathComponent : titleID
        let resolvedFramework = frameworkURL ?? frameworkExecutable.deletingLastPathComponent()
        GameCheatsStore(
            titleID: resolvedTitleID,
            appFolder: gameDirectory,
            frameworkURL: resolvedFramework
        ).seedBundledCheatsIfNeeded(fileManager: fm)
    }

    /// `KEY=VALUE` lines in order: `#` starts a comment line, blank lines and lines without `=` or with an empty key
    /// are skipped, whitespace around a line is trimmed (as `boot_env` reads `env.txt`).
    public static func parseEnvFile(_ text: String) -> [(key: String, value: String)] {
        var result: [(key: String, value: String)] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
            result.append((key: String(line[..<eq]), value: String(line[line.index(after: eq)...])))
        }
        return result
    }
}
