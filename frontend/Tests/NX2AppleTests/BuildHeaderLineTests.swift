import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXModel

@MainActor final class BuildHeaderLineTests: IsolatedDefaultsTestCase {
    private func text(_ build: BuildStore) -> String { BuildHeaderLine.text(build, { $0 }) }

    func testFailedFirstStartCheckDoesNotMarkAFinishedMacBuildAsFailed() {
        let build = LauncherStores(defaults: testDefaults).build
        build.stages = [Stage(id: 1, name: "preflight", state: .failed, nameKey: "stage.preflight", weight: 1)]
        XCTAssertEqual(text(build), "build.header.failed · stage.preflight")
        build.macAppPath = "/fixture/Game.app"
        build.done = true
        XCTAssertEqual(text(build), "build.header.built")
    }
}
