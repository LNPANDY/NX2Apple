import XCTest
@testable import NXCore

final class ModBuilderTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var mod: URL { root.appendingPathComponent("mod with spaces") }
    private var script: URL { mod.appendingPathComponent("mals_po.py") }
    private var output: URL { mod.appendingPathComponent("romfs") }
    private var manifest: URL { mod.appendingPathComponent(ModRecipe.filename) }
    private var image: URL { root.appendingPathComponent("Game.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img") }
    private let tid = "0400486024DEC000"
    private var game: ModGame { ModGame(app: root.appendingPathComponent("Game.app").path, output: root.path, titleID: tid) }
    private let command = ["mals_po.py", "build", "{game}", "EUen", "hr.json", "{out}", "--as", "USen", "--as", "EUen"]

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: mod, withIntermediateDirectories: true)
        try fm.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeRecipe()
        try Data("pass".utf8).write(to: script)
        try Data("translation".utf8).write(to: mod.appendingPathComponent("hr.json"))
        try fixture().write(to: image)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func writeRecipe(needs: [String] = ["Pack/ZsDic.pack.zs", "Mals"], build: [String]? = nil) throws {
        try JSONEncoder().encode(["needs": needs, "build": build ?? command]).write(to: manifest)
    }

    /// Breadth-first DMROMFS1 with a nested folder and an unrequested sibling in Pack.
    private func fixture(child: String = "nested", offset: UInt64 = 32, cycle: Bool = false) -> Data {
        var index = Data(), names = Data()
        func le<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
        func add(_ name: String, _ a: UInt64, _ b: UInt64, _ type: UInt8 = 0) {
            index += le(a) + le(b) + le(UInt32(names.count)) + le(UInt16(name.utf8.count)) + Data([type, 0])
            names += Data(name.utf8)
        }
        add("", 1, 2)
        add("Mals", 3, 2)
        add("Pack", 5, 2)
        add("EUen.Product.110.sarc.zs", 33, 1, 1)
        add(child, cycle ? 4 : 7, 1)
        add("Private", 34, 1, 1)
        add("ZsDic.pack.zs", offset, 1, 1)
        add("other", 35, 1, 1)
        return Data("DMROMFS1".utf8) + le(UInt64(36)) + le(UInt64(index.count + names.count))
            + le(UInt64(8)) + Data("abcd".utf8) + index + names
    }

    private func run(_ body: String) async throws {
        try Data(body.utf8).write(to: script)
        let runner = SystemProcessRunner()
        let python = try XCTUnwrap(runner.output("/usr/bin/xcrun", ["--find", "python3"])?.trimmingCharacters(in: .whitespacesAndNewlines))
        try await ModBuilder(runner: runner).build(ModRecipe(folder: mod), game: game, python: python)
    }

    func testPublishedRecipeShapeRunsWithOnlyDeclaredFilesAndLiteralArguments() async throws {
        let literal = "$(echo hi); argument with spaces"
        try writeRecipe(build: command + [literal])
        try Data("raise RuntimeError('untrusted startup')".utf8).write(to: mod.appendingPathComponent("sitecustomize.py"))
        let outside = root.appendingPathComponent("private")
        try Data("keep".utf8).write(to: outside)
        try fm.createSymbolicLink(at: mod.appendingPathComponent("link"), withDestinationURL: outside)
        try await run("""
            import os, sys
            from pathlib import Path
            _, action, game, lang, tr, out, *args = sys.argv
            assert [action, lang, tr] == ['build', 'EUen', 'hr.json']
            assert args == ['--as', 'USen', '--as', 'EUen', '\(literal)']
            assert Path(tr).read_text() == 'translation'
            assert not Path('romfs').exists()
            for path, mode in [('link', 'rb'), ('../private', 'wb'), (tr, 'wb'), (game + '/extra', 'wb')]:
                try: open(path, mode)
                except PermissionError: pass
                else: raise AssertionError(path)
            g = Path(game)
            assert not (g/'Pack/Private').exists()
            data = (g/'Pack/ZsDic.pack.zs').read_bytes() + (g/'Mals/EUen.Product.110.sarc.zs').read_bytes()
            (Path(out)/'Mals').mkdir()
            (Path(out)/'Mals/result').write_bytes(data + (g/'Mals/nested/other').read_bytes())
            """)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Mals/result")), Data("abd".utf8))
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: image), fixture())
    }

    func testBuildFolderFallbackSkipsIncompleteAndOtherTitles() async throws {
        try fm.removeItem(at: image)
        for (key, version) in [(tid, "v2"), (tid, "v10"), (tid, "v11.partial"), ("0100000000000000", "v12")] {
            let url = root.appendingPathComponent("\(key)_build/extract/\(version)/RomFS.img")
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (version == "v10" ? fixture() : Data()).write(to: url)
        }
        try await run("from pathlib import Path\nimport sys\n(Path(sys.argv[5])/'ok').write_text('done')")
        XCTAssertTrue(fm.fileExists(atPath: output.appendingPathComponent("ok").path))
    }

    func testRejectsMalformedRecipesAndLinks() throws {
        for path in ["/a", "..", ".", "", "a/../b", "a//b", "a\\b", "a\0b", "a:b"] {
            try writeRecipe(needs: [path])
            XCTAssertThrowsError(try ModRecipe(folder: mod))
            try writeRecipe(build: [path + "/x.py", "{game}", "{out}"])
            XCTAssertThrowsError(try ModRecipe(folder: mod))
        }
        for args in [[], ["-c", "{game}", "{out}"], ["mals_po.py", "{out}"], ["mals_po.py", "{game}"]] {
            try writeRecipe(build: args)
            XCTAssertThrowsError(try ModRecipe(folder: mod))
        }
        try writeRecipe()
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: mod)
        XCTAssertThrowsError(try ModRecipe(folder: alias))
        for file in [script, manifest] {
            let outside = root.appendingPathComponent(file.lastPathComponent)
            try fm.moveItem(at: file, to: outside)
            try fm.createSymbolicLink(at: file, withDestinationURL: outside)
            XCTAssertThrowsError(try ModRecipe(folder: mod))
            try fm.removeItem(at: file)
            try fm.moveItem(at: outside, to: file)
        }
    }

    func testBadIndexOrMissingInputNeverStartsTheScript() async throws {
        let runner = FakeProcessRunner()
        for bytes in [fixture(child: "../escaped"), fixture(child: "/tmp"), fixture(offset: .max),
                      fixture(cycle: true), Data("DMROMFS1".utf8), fixture()] {
            try bytes.write(to: image)
            if bytes == fixture() { try writeRecipe(needs: ["unavailable"]) }
            do {
                try await ModBuilder(runner: runner).build(ModRecipe(folder: mod), game: game, python: "/usr/bin/python3")
                XCTFail("Invalid input accepted")
            } catch let error as ModBuildError {
                XCTAssertEqual(error, bytes == fixture() ? .missing("unavailable") : .image)
            }
        }
        XCTAssertTrue(runner.launches.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: output.path))
    }

    func testFailedAndUnsafeResultsAreNeverPublished() async throws {
        for body in ["pass", "import sys; from pathlib import Path; (Path(sys.argv[5])/'escape').symlink_to('/tmp')",
                     "import sys; from pathlib import Path; (Path(sys.argv[5])/'partial').touch(); sys.exit('bad translation')"] {
            do { try await run(body); XCTFail("Missing or unsafe output installed") }
            catch let error as ModBuildError {
                XCTAssertEqual(error, body.contains("sys.exit") ? .failed(1, "bad translation") : .output)
            }
            XCTAssertFalse(fm.fileExists(atPath: output.path))
        }
    }

    func testChangedScriptAndExistingOutputBlockExecution() async throws {
        let runner = FakeProcessRunner()
        let recipe = try ModRecipe(folder: mod)
        try Data("changed".utf8).write(to: script)
        for expected in [ModBuildError.changed, .publish] {
            if expected == .publish { try fm.createSymbolicLink(at: output, withDestinationURL: root) }
            do {
                try await ModBuilder(runner: runner).build(recipe, game: game, python: "/usr/bin/python3")
                XCTFail("Unexpected build")
            } catch let error as ModBuildError { XCTAssertEqual(error, expected) }
        }
        XCTAssertTrue(runner.launches.isEmpty)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: output.path), root.path)
    }

    func testCancellationAndCompetingOutputDiscardTheStage() async throws {
        let recipe = try ModRecipe(folder: mod)
        let game = self.game
        for cancel in [true, false] {
            let runner = FakeProcessRunner()
            let built = expectation(description: "script wrote output")
            let finish = DispatchSemaphore(value: 0)
            runner.onStart = { launch in
                let out = URL(fileURLWithPath: launch.arguments[launch.arguments.count - 5])
                do { try Data([1]).write(to: out.appendingPathComponent("new")) }
                catch { XCTFail(error.localizedDescription) }
                built.fulfill()
                _ = finish.wait(timeout: .now() + 5)
            }
            let work = Task { try await ModBuilder(runner: runner).build(recipe, game: game, python: "/usr/bin/python3") }
            await fulfillment(of: [built], timeout: 5)
            if cancel { work.cancel() }
            else {
                try fm.createDirectory(at: output, withIntermediateDirectories: false)
                try Data([2]).write(to: output.appendingPathComponent("existing"))
            }
            finish.signal()
            do { try await work.value; XCTFail("Should not publish") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch let error as ModBuildError { XCTAssertFalse(cancel); XCTAssertEqual(error, .publish) }
            let launch = try XCTUnwrap(runner.launches.first)
            XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(launch.directory)))
            if cancel { XCTAssertFalse(fm.fileExists(atPath: output.path)) }
            else { XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), ["existing"]) }
        }
    }
}
