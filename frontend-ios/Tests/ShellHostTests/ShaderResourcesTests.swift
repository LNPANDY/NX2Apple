import AppleArchive
import Foundation
import ShellUI
import System
import Testing
@testable import ShellHost

@MainActor @Suite struct ShaderResourcesTests {
    private let shader = "b-3f9a2c/example.metallib"

    private func archive(_ text: String, in box: Sandbox, at archive: URL) throws {
        let source = box.root.appendingPathComponent("shader-input")
        try box.write(text, to: source.appendingPathComponent(shader))
        let keys = try #require(ArchiveHeader.FieldKeySet("TYP,PAT,DAT"))
        try ArchiveByteStream.withFileStream(path: FilePath(archive.path), mode: .writeOnly,
                                             options: [.create, .truncate], permissions: .ownerReadWrite) { file in
            try ArchiveByteStream.withCompressionStream(using: .lzfse, writingTo: file) { compressed in
                try ArchiveStream.withEncodeStream(writingTo: compressed) {
                    try $0.writeDirectoryContents(archiveFrom: FilePath(source.path), keySet: keys)
                }
            }
        }
    }

    private func msl(_ game: LaunchableGame, in box: Sandbox) throws -> String {
        let plan = EngineLaunchPlan.make(game: game, appResources: box.root, documents: box.appData.deletingLastPathComponent(), envFileText: nil)
        return try #require(plan.environment["DM_MSL_DIR"])
    }

    @Test func playExtractsOnceAndRetriesAnInterruptedUpdate() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let save = gameFolder.appendingPathComponent("save/progress.sav")
        let otherCache = box.appData.appendingPathComponent(Fixtures.chain + "/.shader-resources/msl-" + UUID().uuidString + "/" + shader)
        try box.write("player save", to: save)
        try box.write("other game shaders", to: otherCache)
        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        let secondShader = "b-3f9a2c/large.metallib"
        let large = String(repeating: "z", count: 4 * 1024 * 1024)
        try box.write(large, to: box.root.appendingPathComponent("shader-input/" + secondShader))
        let first = framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try archive("first", in: box, at: first)
        await model.playNow(Fixtures.orbit)
        let firstGame = try #require(launcher.launched.first), firstCache = try #require(firstGame.shaderResourcesURL)
        #expect(try msl(firstGame, in: box) == firstCache.path)
        #expect(try String(contentsOf: firstCache.appendingPathComponent(shader), encoding: .utf8) == "first")

        // A repeated Play can use the published files even if the archive can no longer be read.
        let abandoned = firstCache.deletingLastPathComponent().appendingPathComponent("msl-" + UUID().uuidString)
        try box.write("old", to: abandoned.appendingPathComponent(shader))   // Terminated after publishing, before cleanup.
        try Data([0]).write(to: first)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.count == 2 && launcher.launched.last?.shaderResourcesURL == firstCache)
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))

        let next = framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try FileManager.default.removeItem(at: first)
        try archive("later", in: box, at: next)   // Same paths, chain and byte counts as the previous export.
        let complete = try Data(contentsOf: next)
        try complete.prefix(complete.count / 2).write(to: next)   // Truncate the multi-block LZFSE stream.
        await model.playNow(Fixtures.orbit)
        #expect(model.notice != nil && launcher.launched.count == 2)
        #expect(!model.launchingGame)
        let cache = gameFolder.appendingPathComponent(".shader-resources")
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path) == [firstCache.lastPathComponent])

        try complete.write(to: next)   // Retry the same export with the full archive.
        await model.playNow(Fixtures.orbit)
        let updatedGame = try #require(launcher.launched.last), updated = try #require(updatedGame.shaderResourcesURL)
        #expect(launcher.launched.count == 3 && updated != firstCache)
        #expect(!model.launchingGame)
        #expect(try String(contentsOf: updated.appendingPathComponent(shader), encoding: .utf8) == "later")
        #expect(try String(contentsOf: updated.appendingPathComponent(secondShader), encoding: .utf8) == large)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path) == [updated.lastPathComponent])
        #expect(try String(contentsOf: save, encoding: .utf8) == "player save")
        #expect(try Data(contentsOf: gameFolder.appendingPathComponent("romfs/fixture.marker")).isEmpty)
        #expect(try String(contentsOf: otherCache, encoding: .utf8) == "other game shaders")
    }

    @Test func interruptedExtractionsAreRemovedBeforeRetryOrCacheHit() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        let packed = framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try archive("ready", in: box, at: packed)
        let cache = gameFolder.appendingPathComponent(".shader-resources")
        let interrupted = cache.appendingPathComponent(".partial-" + UUID().uuidString)
        let similar = cache.appendingPathComponent(interrupted.lastPathComponent + ".saved")
        let regularFile = cache.appendingPathComponent(".partial-" + UUID().uuidString)
        try box.write("kept", to: similar.appendingPathComponent("marker"))
        try box.write("kept", to: regularFile)
        for count in 1...2 {
            // The second launch has to use the existing cache, and still remove an abandoned partial directory.
            if count == 2 { try Data([0]).write(to: packed) }
            try box.write("unfinished", to: interrupted.appendingPathComponent(shader))
            await model.playNow(Fixtures.orbit)
            #expect(launcher.launched.count == count)
            #expect(!FileManager.default.fileExists(atPath: interrupted.path))
            #expect(try String(contentsOf: similar.appendingPathComponent("marker"), encoding: .utf8) == "kept")
            #expect(try String(contentsOf: regularFile, encoding: .utf8) == "kept")
        }
    }

    @Test func looseShadersAndPlayerOverrideRetainTheirPaths() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try box.write("bundled", to: framework.appendingPathComponent("msl/" + shader))
        try Data([0]).write(to: framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar"))
        // A legacy framework only needs to allow traversal to its known shader path.
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: framework.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: framework.path) }
        await model.playNow(Fixtures.orbit)
        let legacy = try #require(launcher.launched.first)
        #expect(legacy.shaderResourcesURL == nil)
        #expect(try msl(legacy, in: box) == framework.appendingPathComponent("msl").path)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: framework.path)
        try FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        let override = gameFolder.appendingPathComponent("msl")
        try box.write("custom", to: override.appendingPathComponent(shader))
        await model.playNow(Fixtures.orbit)
        let custom = try #require(launcher.launched.last)
        #expect(launcher.launched.count == 2 && custom.shaderResourcesURL == nil)
        #expect(try msl(custom, in: box) == override.path)
        #expect(!FileManager.default.fileExists(atPath: gameFolder.appendingPathComponent(".shader-resources").path))
    }

    @Test func profileShaderDirectoryBypassesArchivePreparation() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let gameRoot = box.games.appendingPathComponent(Fixtures.orbit)
        let custom = box.root.appendingPathComponent("custom-msl")
        try box.write("profile shaders", to: custom.appendingPathComponent(shader))
        let profile: [String: Any] = [
            "game": Fixtures.orbit, "settings": [
                ["env": "DM_MSL_DIR", "kind": "choice", "label": "Shaders", "note": "",
                 "default": custom.path, "options": [[custom.path, "Custom"]]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: profile).write(to: gameRoot.appendingPathComponent("launcher.json"))
        let archive = gameRoot.appendingPathComponent("DmGame.framework/msl-" + UUID().uuidString + ".aar")
        try Data([0]).write(to: archive)

        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.playNow(Fixtures.orbit)
        let game = try #require(launcher.launched.first)
        #expect(game.shaderResourcesURL == nil && game.environment["DM_MSL_DIR"] == custom.path)
        #expect(try msl(game, in: box) == custom.path)
        #expect(!FileManager.default.fileExists(atPath: gameFolder.appendingPathComponent(".shader-resources").path))
    }

    @Test func externalizedShadersRequireExternalMslFolderAndLaunchFromDataURL() async throws {
        let box = try Sandbox()
        let externalData = box.root.appendingPathComponent("external-drive/\(Fixtures.orbit)", isDirectory: true)
        try box.write("", to: externalData.appendingPathComponent("romfs/fixture.marker"))
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))

        let cfg = box.config()
        let defaults = cfg.defaults("shell")
        // Point the game directly at externalData via per-game folder bookmark stand-in: put data in Documents/games/<ID> first, or test external dataURL directly.
        let appGameFolder = try box.giveAppData()
        let launcher = RecordingLauncher(), model = ShellHostModel(config: cfg, launcher: launcher)

        // Missing msl/ marks the game as needing a data update and blocks launch.
        let detailMissing = try #require(model.details.first { $0.game.id == Fixtures.orbit })
        #expect(detailMissing.game.state == .needsDataUpdate(staleChain: false))
        #expect(detailMissing.dataNote.contains("msl"))
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.isEmpty)

        // An unjoined .nxpart file inside msl/ still blocks launch.
        let partialPart = appGameFolder.appendingPathComponent("msl/b-3f9a2c/shaders.img.nxpart.0000.0002")
        try box.write("half", to: partialPart)
        model.reload()
        #expect(model.details.first { $0.game.id == Fixtures.orbit }?.game.state == .needsDataUpdate(staleChain: false))
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.isEmpty)

        // Once the external msl/ tree is whole in dataURL (or appFolder), launch succeeds and DM_MSL_DIR points to it.
        try FileManager.default.removeItem(at: appGameFolder.appendingPathComponent("msl"))
        let planGame = LaunchableGame(
            titleID: Fixtures.orbit,
            name: "Orbit",
            manifest: try #require(GameCatalogue.read(directory: box.games.appendingPathComponent(Fixtures.orbit)).manifest),
            directory: box.games.appendingPathComponent(Fixtures.orbit),
            frameworkURL: framework,
            dataURL: externalData,
            appFolder: appGameFolder,
            environment: [:]
        )
        try box.write("external-shader", to: externalData.appendingPathComponent("msl/" + shader))
        #expect(try msl(planGame, in: box) == externalData.appendingPathComponent("msl").path)

        try box.write("app-folder-shader", to: appGameFolder.appendingPathComponent("msl/" + shader))
        model.reload()
        #expect(model.details.first { $0.game.id == Fixtures.orbit }?.game.state == .playable)
        await model.playNow(Fixtures.orbit)
        let launched = try #require(launcher.launched.first)
        #expect(try msl(launched, in: box) == appGameFolder.appendingPathComponent("msl").path)
        _ = defaults
    }

    private func installMatchedIdentity(for imgURL: URL, in box: Sandbox) throws {
        let identity = try #require(RomfsIdentity.ofImage(at: imgURL))
        let hex = String(format: "%016llx", identity.index)
        let manifestURL = box.games.appendingPathComponent(Fixtures.orbit).appendingPathComponent("game.manifest.json")
        let manifestText = try String(contentsOf: manifestURL, encoding: .utf8)
            .replacingOccurrences(of: "\"DMROMFSID1 fixture\"",
                                  with: "\"DMROMFSID1 title=\(Fixtures.orbit) version=1.0 build=v0 size=\(identity.size) index=\(hex)\"")
        try Data(manifestText.utf8).write(to: manifestURL)
    }

    private func makeHotFramework(in hotRoot: URL, copyingBundledGameDir bundledDir: URL, builtAt: String) throws -> URL {
        let fm = FileManager.default
        let tid = Fixtures.orbit
        let fwName = "DmGame\(tid).framework"
        let exeName = "DmGame\(tid)"
        let hotFW = hotRoot.appendingPathComponent(fwName, isDirectory: true)
        try fm.createDirectory(at: hotFW.appendingPathComponent("dm", isDirectory: true), withIntermediateDirectories: true)
        let manifestText = try String(contentsOf: bundledDir.appendingPathComponent("game.manifest.json"), encoding: .utf8)
            .replacingOccurrences(of: "\"schema\": 1,", with: "\"schema\": 1,\n  \"built_at\": \"\(builtAt)\",")
            .replacingOccurrences(of: "\"DmGame.framework\"", with: "\"\(fwName)\"")
            .replacingOccurrences(of: "\"DmGame\"", with: "\"\(exeName)\"")
        try Data(manifestText.utf8).write(to: hotFW.appendingPathComponent("game.manifest.json"))
        try fm.copyItem(at: bundledDir.appendingPathComponent("launcher.json"), to: hotFW.appendingPathComponent("dm/launcher.json"))
        try Data("hot-exe".utf8).write(to: hotFW.appendingPathComponent(exeName))
        return hotFW
    }

    @Test func trailerShadersTakePriorityOverStaleDocumentsFolderAndOmitDMMSLDir() async throws {
        let box = try Sandbox()
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        try? FileManager.default.removeItem(at: box.appData.appendingPathComponent(Fixtures.orbit))

        let base = ShellDataFolderTests.dmromfs(ShellDataFolderTests.indexA)
        let image = ShellDataFolderTests.dmromfsWithTrailer(base, gfxAPI: 1, chain: "b-3f9a2c")
        let imgURL = box.appData.appendingPathComponent(Fixtures.orbit + "/romfs.img")
        try FileManager.default.createDirectory(at: imgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try image.write(to: imgURL)
        try installMatchedIdentity(for: imgURL, in: box)

        // Stale loose Documents/games/<id>/msl folder from an older chain must be ignored when romfs trailer is active.
        try box.write("stale-documents", to: box.appData.appendingPathComponent(Fixtures.orbit + "/msl/b-old999/example.metallib"))

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.waitForStartupTasks()
        await model.waitForDataChecks()
        #expect(model.details.first { $0.id == Fixtures.orbit }?.game.state == .playable)

        await model.playNow(Fixtures.orbit)
        let launched = try #require(launcher.launched.first)
        #expect(launched.usesEmbeddedShaderTrailer)
        #expect(launched.shaderResourcesURL == nil)
        let plan = EngineLaunchPlan.make(game: launched, appResources: box.root,
                                         documents: box.appData.deletingLastPathComponent(), envFileText: nil)
        #expect(plan.environment["DM_MSL_DIR"] == nil)
    }

    @Test func staleTrailerMarksNeedsDataUpdateAndRefusesPlayNow() async throws {
        let box = try Sandbox()
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        try? FileManager.default.removeItem(at: box.appData.appendingPathComponent(Fixtures.orbit))

        let base = ShellDataFolderTests.dmromfs(ShellDataFolderTests.indexA)
        let staleImage = ShellDataFolderTests.dmromfsWithTrailer(base, gfxAPI: 1, chain: "b-stale0")
        let imgURL = box.appData.appendingPathComponent(Fixtures.orbit + "/romfs.img")
        try FileManager.default.createDirectory(at: imgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try staleImage.write(to: imgURL)
        try installMatchedIdentity(for: imgURL, in: box)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.waitForStartupTasks()
        await model.waitForDataChecks()

        let detail = try #require(model.details.first { $0.id == Fixtures.orbit })
        #expect(detail.game.state == .needsDataUpdate(staleChain: true))
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.isEmpty)
    }

    @Test func tier4FallbackBundledFrameworkServesFolderAndArchiveDuringPlayNow() async throws {
        // Case A: Newer hot framework stripped msl/, older bundled framework keeps loose msl/ folder.
        let boxFolder = try Sandbox()
        _ = try boxFolder.giveAppData()
        let bundledGameA = boxFolder.games.appendingPathComponent(Fixtures.orbit)
        let bundledFW = bundledGameA.appendingPathComponent("DmGame.framework")
        let hotRootA = boxFolder.root.appendingPathComponent("HotA", isDirectory: true)
        _ = try makeHotFramework(in: hotRootA, copyingBundledGameDir: bundledGameA, builtAt: "2099-01-01T00:00:00Z")

        var cfgA = boxFolder.config()
        cfgA.hotFrameworksRoot = hotRootA
        let launcherA = RecordingLauncher()
        let modelA = ShellHostModel(config: cfgA, launcher: launcherA)
        await modelA.playNow(Fixtures.orbit)
        let launchedA = try #require(launcherA.launched.first)
        #expect(launchedA.fallbackBundledFrameworkURL?.standardizedFileURL == bundledFW.standardizedFileURL)
        #expect(try msl(launchedA, in: boxFolder) == bundledFW.appendingPathComponent("msl").path)

        // Case B: Older bundled framework holds legacy msl-<UUID>.aar archive while hot framework stripped msl/.
        let boxAar = try Sandbox()
        _ = try boxAar.giveAppData()
        let bundledGameB = boxAar.games.appendingPathComponent(Fixtures.orbit)
        let bundledAarFW = bundledGameB.appendingPathComponent("DmGame.framework")
        try? FileManager.default.removeItem(at: bundledAarFW.appendingPathComponent("msl"))
        let bundledAar = bundledAarFW.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try archive("fallback-aar", in: boxAar, at: bundledAar)

        let hotRootB = boxAar.root.appendingPathComponent("HotB", isDirectory: true)
        _ = try makeHotFramework(in: hotRootB, copyingBundledGameDir: bundledGameB, builtAt: "2099-01-01T00:00:00Z")

        var cfgB = boxAar.config()
        cfgB.hotFrameworksRoot = hotRootB
        let launcherB = RecordingLauncher()
        let modelB = ShellHostModel(config: cfgB, launcher: launcherB)
        await modelB.playNow(Fixtures.orbit)
        let launchedB = try #require(launcherB.launched.first)
        let unpackedPath = try msl(launchedB, in: boxAar)
        #expect(try String(contentsOfFile: unpackedPath + "/" + shader, encoding: .utf8) == "fallback-aar")
    }

    @Test func staleChainOverrideDirectoryDoesNotSkipArchiveUnpack() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        let packed = framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try archive("fresh-aar", in: box, at: packed)

        // Stale shaders from an older chain under appFolder/msl must not prevent unpacking the matching .aar.
        try box.write("stale", to: gameFolder.appendingPathComponent("msl/b-stale0000000/old.metallib"))
        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.playNow(Fixtures.orbit)
        let launched = try #require(launcher.launched.last)
        let unpackedURL = try #require(launched.shaderResourcesURL)
        #expect(try String(contentsOf: unpackedURL.appendingPathComponent(shader), encoding: .utf8) == "fresh-aar")

        // A matching chain under appFolder/msl still skips unpacking.
        try box.write("override", to: gameFolder.appendingPathComponent("msl/" + shader))
        await model.playNow(Fixtures.orbit)
        let launchedOverride = try #require(launcher.launched.last)
        #expect(launchedOverride.shaderResourcesURL == nil)
    }

    @Test func emptyOverrideDirectoryStillSkipsArchiveUnpack() async throws {
        let box = try Sandbox(), gameFolder = try box.giveAppData()
        let framework = box.games.appendingPathComponent(Fixtures.orbit + "/DmGame.framework")
        try? FileManager.default.removeItem(at: framework.appendingPathComponent("msl"))
        let packed = framework.appendingPathComponent("msl-" + UUID().uuidString + ".aar")
        try archive("fresh-aar", in: box, at: packed)
        try FileManager.default.createDirectory(at: gameFolder.appendingPathComponent("msl", isDirectory: true), withIntermediateDirectories: true)

        let launcher = RecordingLauncher(), model = ShellHostModel(config: box.config(), launcher: launcher)
        await model.playNow(Fixtures.orbit)
        let launched = try #require(launcher.launched.last)
        #expect(launched.shaderResourcesURL == nil)
    }
}
