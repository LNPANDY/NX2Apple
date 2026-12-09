import XCTest
@testable import NXCore

/// The images one platform's build leaves for the other's (#708): which ones the launcher names to the build script, the identity file
/// that goes along with the image the archive step copies, and the probe for the script's option. The script itself checks each image.
final class RomFSImageReuseTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("nxnative-romfs-reuse-" + UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ rel: String, _ text: String = "x") throws {
        let path = root + "/" + rel
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testOnlyImagesWithAnIdentityAreNamed() throws {
        let key = "0100AAAA00000000"
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key), [])
        try write("games/\(key)/romfs.img")
        try write("\(key).app/Contents/Resources/romfs.img")
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key), [], "an image copied before identity files is not vouched for")
        try write("\(key).app/Contents/Resources/romfs.img.id")
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key), [root + "/\(key).app/Contents/Resources/romfs.img"])
        try write("games/\(key)/romfs.img.id")
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key),
                       [root + "/games/\(key)/romfs.img", root + "/\(key).app/Contents/Resources/romfs.img"])
        try write("games/0100BBBB00000000/romfs.img"); try write("games/0100BBBB00000000/romfs.img.id")
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key).count, 2, "another game's image is not named")
    }

    func testRenamedMacAppOfThisGameIsNamedWhileOtherAppsAndSymlinksAreSkipped() throws {
        let key = "0100AAAA00000000"
        try write("Hollow Knight.app/Contents/Resources/romfs.img")
        try write("Hollow Knight.app/Contents/Resources/romfs.img.id", "{\"title\": \"0100aaaa00000000\", \"version\": \"v0\"}\n")
        try write("Celeste.app/Contents/Resources/romfs.img")
        try write("Celeste.app/Contents/Resources/romfs.img.id", "{\"title\": \"0100bbbb00000000\", \"version\": \"v0\"}\n")
        let plistApp = URL(fileURLWithPath: root + "/Hollow Knight [\(key)].app/Contents")
        try FileManager.default.createDirectory(at: plistApp.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["DMTitleID": key], format: .xml, options: 0)
            .write(to: plistApp.appendingPathComponent("Info.plist"))
        try write("Hollow Knight [\(key)].app/Contents/Resources/romfs.img")
        try write("Hollow Knight [\(key)].app/Contents/Resources/romfs.img.id", "legacy-id")
        try FileManager.default.createSymbolicLink(
            atPath: root + "/Linked.app",
            withDestinationPath: root + "/Hollow Knight.app"
        )
        XCTAssertEqual(
            RomFSArchive.reusableImages(root: root, key: key),
            [
                root + "/Hollow Knight [\(key)].app/Contents/Resources/romfs.img",
                root + "/Hollow Knight.app/Contents/Resources/romfs.img",
            ]
        )
    }

    func testAKeyWithoutATitleIDNamesEveryGamesImage() throws {   // Game.nsp: the games folder is named after the framework's title ID (#515)
        let key = "Game-1a2b3c4d"
        try write("games/0100AAAA00000000/romfs.img"); try write("games/0100AAAA00000000/romfs.img.id")
        try write("games/0100BBBB00000000/romfs.img")   // no identity
        try write("\(key).app/Contents/Resources/romfs.img"); try write("\(key).app/Contents/Resources/romfs.img.id")
        XCTAssertEqual(RomFSArchive.reusableImages(root: root, key: key),
                       [root + "/games/0100AAAA00000000/romfs.img", root + "/\(key).app/Contents/Resources/romfs.img"])
    }

    func testTheIdentityGoesWithTheImageAndAStaleOneGoes() throws {
        try write("extract/v0/RomFS.img.id", "{\"version\": \"v0\"}")
        try write("games/id/romfs.img.id", "stale")
        RomFSArchive.copyImageIdentity(of: root + "/extract/v0/RomFS.img", to: root + "/games/id/romfs.img")
        XCTAssertEqual(try String(contentsOfFile: root + "/games/id/romfs.img.id", encoding: .utf8), "{\"version\": \"v0\"}")
        try FileManager.default.removeItem(atPath: root + "/extract/v0/RomFS.img.id")
        RomFSArchive.copyImageIdentity(of: root + "/extract/v0/RomFS.img", to: root + "/games/id/romfs.img")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/games/id/romfs.img.id"))
    }

    func testTheOptionIsPassedOnlyToAScriptThatHasIt() throws {
        try write("engine/scripts/build_ipa_from_nsp.py", "ap.add_argument('--work-dir')\n")
        XCTAssertFalse(RepoLayout.supportsRomfsFrom(root + "/engine"))
        try write("engine/scripts/build_ipa_from_nsp.py", "ap.add_argument('--romfs-from', action='append')\n")
        XCTAssertTrue(RepoLayout.supportsRomfsFrom(root + "/engine"))
    }

    func testExtractDirectoryAndOutOfRootMacAppImagesRequireIdentityAndTitleMatch() throws {
        let key = "0100AAAA00000000"
        let outDir = root + "/out"
        let workDir = root + "/work"
        let macApp = root + "/external/MyGame.app"
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        // extract/v1 without .id must be excluded
        try write("work/extract/v1/RomFS.img", "DMROMFS1-v1")
        // extract/v2 with matching titleID must be included
        try write("work/extract/v2/RomFS.img", "DMROMFS1-v2")
        try write("work/extract/v2/RomFS.img.id", "{\"title\": \"\(key.lowercased())\"}\n")
        // extract/v3 belonging to another title must be excluded
        try write("work/extract/v3/RomFS.img", "DMROMFS1-v3")
        try write("work/extract/v3/RomFS.img.id", "{\"title\": \"0100bbbb00000000\"}\n")
        // extract/v4 newest matching must appear before v2
        try write("work/extract/v4/RomFS.img", "DMROMFS1-v4")
        try write("work/extract/v4/RomFS.img.id", "{\"title\": \"\(key)\"}\n")
        // out-of-root Mac .app matching titleID
        try write("external/MyGame.app/Contents/Resources/romfs.img", "DMROMFS1-app")
        try write("external/MyGame.app/Contents/Resources/romfs.img.id", "{\"title\": \"\(key)\"}\n")

        let found = RomFSArchive.reusableImages(root: outDir, key: key, workDir: workDir, macAppPath: macApp)
        XCTAssertEqual(found, [
            workDir + "/extract/v4/RomFS.img",
            workDir + "/extract/v2/RomFS.img",
            macApp + "/Contents/Resources/romfs.img",
        ])

        // Mismatched macAppPath must be excluded
        try write("external/OtherGame.app/Contents/Resources/romfs.img", "DMROMFS1-other")
        try write("external/OtherGame.app/Contents/Resources/romfs.img.id", "{\"title\": \"0100cccc00000000\"}\n")
        let withOtherApp = RomFSArchive.reusableImages(
            root: outDir,
            key: key,
            workDir: workDir,
            macAppPath: root + "/external/OtherGame.app"
        )
        XCTAssertEqual(withOtherApp, [
            workDir + "/extract/v4/RomFS.img",
            workDir + "/extract/v2/RomFS.img",
        ])
    }

    func testNestedPlugInsBundlesAndLegacyResourcesFallback() throws {
        let key = "0100AAAA00000000"
        let nestedApp = root + "/NestedGame.app"
        let legacyApp = root + "/LegacyGame.app"

        // New Mac .app without Contents/Resources/romfs.img symlink: payload in Contents/PlugIns/*.bundle,
        // sidecar romfs.img.id retained at Contents/Resources/romfs.img.id.
        try write("NestedGame.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img", "DMROMFS1-nested")
        try write("NestedGame.app/Contents/Resources/romfs.img.id", "{\"title\": \"\(key.lowercased())\"}\n")
        try write("NestedGame.app/Contents/PlugIns/ShaderLibraries.bundle/Contents/Resources/msl/a.metallib", "m")
        try write("NestedGame.app/Contents/PlugIns/AddOnContent.bundle/Contents/Resources/aoc/0.img", "a")
        try write("NestedGame.app/Contents/PlugIns/PipelineArchive.bundle/Contents/Resources/pso/p.bin", "p")
        try write("NestedGame.app/Contents/PlugIns/GameData1.bundle/Contents/Resources/p1/romfs.img", "sub")

        // Legacy Mac .app layout under Contents/Resources/.
        try write("LegacyGame.app/Contents/Resources/romfs.img", "DMROMFS1-legacy")
        try write("LegacyGame.app/Contents/Resources/romfs.img.id", "{\"title\": \"\(key.lowercased())\"}\n")
        try write("LegacyGame.app/Contents/Resources/msl/a.metallib", "m")
        try write("LegacyGame.app/Contents/Resources/aoc/0.img", "a")
        try write("LegacyGame.app/Contents/Resources/pso/p.bin", "p")
        try write("LegacyGame.app/Contents/Resources/p1/romfs.img", "sub")

        XCTAssertEqual(
            MacGameBundle.romfsImagePath(inApp: nestedApp),
            nestedApp + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img"
        )
        XCTAssertEqual(
            MacGameBundle.romfsIdentityPath(
                forImage: nestedApp + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
                inApp: nestedApp
            ),
            nestedApp + "/Contents/Resources/romfs.img.id"
        )
        XCTAssertEqual(
            MacGameBundle.mslDirectoryPath(inApp: nestedApp),
            nestedApp + "/Contents/PlugIns/ShaderLibraries.bundle/Contents/Resources/msl"
        )
        XCTAssertEqual(
            MacGameBundle.aocDirectoryPath(inApp: nestedApp),
            nestedApp + "/Contents/PlugIns/AddOnContent.bundle/Contents/Resources/aoc"
        )
        XCTAssertEqual(
            MacGameBundle.psoDirectoryPath(inApp: nestedApp),
            nestedApp + "/Contents/PlugIns/PipelineArchive.bundle/Contents/Resources/pso"
        )
        XCTAssertEqual(
            MacGameBundle.subprogramRomfsPath(inApp: nestedApp, index: 1),
            nestedApp + "/Contents/PlugIns/GameData1.bundle/Contents/Resources/p1/romfs.img"
        )

        XCTAssertEqual(MacGameBundle.romfsImagePath(inApp: legacyApp), legacyApp + "/Contents/Resources/romfs.img")
        XCTAssertEqual(MacGameBundle.mslDirectoryPath(inApp: legacyApp), legacyApp + "/Contents/Resources/msl")
        XCTAssertEqual(MacGameBundle.aocDirectoryPath(inApp: legacyApp), legacyApp + "/Contents/Resources/aoc")
        XCTAssertEqual(MacGameBundle.psoDirectoryPath(inApp: legacyApp), legacyApp + "/Contents/Resources/pso")
        XCTAssertEqual(MacGameBundle.subprogramRomfsPath(inApp: legacyApp, index: 1), legacyApp + "/Contents/Resources/p1/romfs.img")

        let found = RomFSArchive.reusableImages(root: root, key: key)
        XCTAssertEqual(found, [
            legacyApp + "/Contents/Resources/romfs.img",
            nestedApp + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
        ])

        // copyImageIdentity must locate Contents/Resources/romfs.img.id when copying from GameData.bundle.
        let copied = root + "/copied/romfs.img"
        try FileManager.default.createDirectory(atPath: root + "/copied", withIntermediateDirectories: true)
        RomFSArchive.copyImageIdentity(
            of: nestedApp + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
            to: copied
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied + ".id"))
    }
}
