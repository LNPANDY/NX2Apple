import XCTest
import NXCore
@testable import NXModel

@MainActor final class ModBuildStoreTests: XCTestCase {
    private actor Builder: ModBuilding {
        var calls: [String] = []
        func build(_ recipe: ModRecipe, game: ModGame, python: String) async throws {
            calls.append(python)
            throw ModBuildError.missing("Pack/input")
        }
    }

    func testOnlyExplicitConfirmationOfCurrentRecipeRunsAndFailuresReachTheLog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let json = #"{"needs":["Pack/input"],"build":["build.py","{game}","{out}"]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent(ModRecipe.filename))
        try Data("pass".utf8).write(to: root.appendingPathComponent("build.py"))

        let builder = Builder(), log = BuildLog(), loc = Localizer(.en)
        let store = ModBuildStore()
        let game = ModGame(app: "", output: "", titleID: "0400486024DEC000")
        await store.prepare(root, game: game, log: log, loc: loc)?.value
        let first = try XCTUnwrap(store.request)
        XCTAssertEqual(first.recipe.needs, ["Pack/input"])
        store.cancel()
        XCTAssertNil(store.request)
        await store.prepare(root, game: game, log: log, loc: loc)?.value
        let second = try XCTUnwrap(store.request)
        XCTAssertNil(store.confirm(first.id, builder: builder, python: "/wrong", log: log, loc: loc))
        let before = await builder.calls
        XCTAssertTrue(before.isEmpty)
        let task = store.confirm(second.id, builder: builder, python: "/launcher/python", log: log, loc: loc)
        XCTAssertNil(store.confirm(second.id, builder: builder, python: "/wrong", log: log, loc: loc))
        XCTAssertNil(store.prepare(root, game: game, log: log, loc: loc))
        await task?.value
        let after = await builder.calls
        XCTAssertEqual(after, ["/launcher/python"])
        XCTAssertNil(store.active)
        XCTAssertTrue(try XCTUnwrap(store.failure).message.contains("Pack/input"))
        XCTAssertTrue(log.text.contains("Pack/input"))
    }
}
