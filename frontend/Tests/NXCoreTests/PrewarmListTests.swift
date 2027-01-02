import Foundation
import XCTest
@testable import NXCore

final class PrewarmListTests: XCTestCase {
    private typealias Outcome = PrewarmList.Outcome

    func testOnlyDocumentedSuccessRepliesCanReachReady() {
        XCTAssertEqual(Outcome(.init(out: #"{"result":"updated","pipelines":23}"#)), .updated(23))
        XCTAssertEqual(Outcome(.init(out: #"{"result":"up_to_date","pipelines":22}"#)), .reused(22))
        XCTAssertEqual(Outcome(.init(out: #"{"result":"not_found"}"#)), .notFound)
        XCTAssertEqual(Outcome(.init(status: 2, out: #"{"result":"unavailable"}"#)), .unavailable)
        for reply in [ProcessResult(out: ""), .failedToStart("missing"),
                      .init(out: #"{"result":"updated"}"#),
                      .init(out: #"{"result":"updated","pipelines":-3}"#),
                      .init(status: 1, out: #"{"result":"up_to_date","pipelines":2}"#),
                      .init(out: #"{"result":"not_found"}"#, timedOut: true),
                      .init(out: #"{"result":"failed","message":"/private/key"}"#)] {
            XCTAssertFalse(Outcome(reply).settled)
        }
    }

    func testOnlyAnAdvertisedSingleProgramNVNAppRunsTheUpdateAndItIsRechecked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appendingPathComponent("Sample.app"), save = dir.appendingPathComponent("player/save")
        let dm = app.appendingPathComponent("Contents/Resources/dm"), bin = app.appendingPathComponent("Contents/MacOS")
        for folder in [dm, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for name in ["nxnative", "dmhost"] {
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: bin.appendingPathComponent(name).path)
        }
        func offer(_ commands: [String]) throws {
            let info: [String: Any] = ["DMTitleID": "0100000000001094", "CFBundleExecutable": "nxnative", "DMLauncherCommands": commands]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        }
        try offer(["update-prewarm"])
        XCTAssertNil(PrewarmList(app: app, save: save))
        try Data().write(to: dm.appendingPathComponent("c1_full.tsv"))
        let list = try XCTUnwrap(PrewarmList(app: app, save: save))
        let runner = FakeProcessRunner()
        runner.answer = { _ in .init(out: #"{"result":"up_to_date","pipelines":20}"#) }
        XCTAssertEqual(list.update(runner: runner), .reused(20))
        XCTAssertEqual(runner.commands, ["nxnative --update-prewarm"])
        XCTAssertEqual(runner.launches.first?.environment?["DM_SAVE"], save.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: save.path))
        let programs = dm.appendingPathComponent("programs.tsv")
        try Data().write(to: programs)
        XCTAssertNil(PrewarmList(app: app, save: save))
        try FileManager.default.removeItem(at: programs)
        try offer([])
        XCTAssertNil(PrewarmList(app: app, save: save))
        XCTAssertEqual(list.update(runner: runner), .unavailable)
        XCTAssertEqual(runner.launches.count, 1)
    }

    func testCountsRecordedComputeAndRenderRowsOnly() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(PrewarmList.Recorded(file))
        try Data("# comment\nC\t1234567890abcdef_b\nM\t-\t01\nR\taa\nR\tbb\nG\tfoo\nS\tbar\n".utf8).write(to: file)
        let rows = try XCTUnwrap(PrewarmList.Recorded(file))
        XCTAssertEqual(rows.compute, 1)
        XCTAssertEqual(rows.render, 2)
    }

    func testHeldConfirmCannotSkipLoadingOrReachGameplay() {
        for button in [LaunchConfirmation.Button.pad, .keyboard] {
            var gate = LaunchConfirmation()
            XCTAssertFalse(gate.change(button, down: true))
            XCTAssertFalse(gate.click())
            gate.ready()
            XCTAssertFalse(gate.change(button, down: true))
            XCTAssertFalse(gate.click())
            XCTAssertFalse(gate.change(button, down: false))
            XCTAssertFalse(gate.change(button, down: true))
            XCTAssertTrue(gate.change(button, down: false))
            XCTAssertFalse(gate.click())
            XCTAssertFalse(gate.change(button, down: false))
        }
    }

    func testRestartDiscardsPendingConfirmAndMouseAlsoRequiresRelease() {
        var gate = LaunchConfirmation()
        gate.ready()
        XCTAssertFalse(gate.change(.pad, down: true))
        gate.cancel()
        gate.ready()
        XCTAssertFalse(gate.click())
        XCTAssertFalse(gate.change(.pad, down: false))
        XCTAssertTrue(gate.click())
        XCTAssertFalse(gate.click())
    }
}
