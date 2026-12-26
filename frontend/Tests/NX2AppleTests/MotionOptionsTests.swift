@testable import MotionInput
import XCTest
@testable import NX2Apple

@MainActor final class MotionOptionsTests: IsolatedDefaultsTestCase {
    func testMotionChoicesAreSparseAndIndependentOfButtons() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Fixture.app")
        let dm = app.appendingPathComponent("Contents/Resources/dm")
        try FileManager.default.createDirectory(at: dm, withIntermediateDirectories: true)
        let json = dm.appendingPathComponent("launcher.json")
        try Data(#"{"settings":[]}"#.utf8).write(to: json)
        var game = LibraryGame(titleID: "0100000000010000", name: "Fixture", appPath: app.path)
        game.launchOptions["DM_PAD_MAP"] = "A=B"
        let file = root.appendingPathComponent("library.json")
        try JSONEncoder().encode([game]).write(to: file)
        let library = GameLibrary(file: file)
        let rows = try XCTUnwrap(game.desktopSettings(repo: root.path, labels: { $0 }, support: root))
        let motion = rows.filter { $0.env.hasPrefix("DM_MOTION") }
        XCTAssertEqual(motion.count, 5)
        func environment() -> [String: String] {
            library.games[0].startEnvironment(controls: [:], settings: rows, mods: [])
        }
        XCTAssertEqual(environment(), ["DM_LAUNCHER": "0", "DM_PAD_MAP": "A=B"])
        for (key, choices) in [
            "DM_MOTION": ["0", "1"], "DM_MOTION_HID": ["0", "1"], "DM_MOTION_ACC_SIGN": ["-1", "1"],
            "DM_MOTION_AXES": ["x,-z,y", "x,z,-y", "x,y,z"], "DM_MOTION_GAIN": ["0", "0.75", "1", "0.50"]
        ] {
            let row = try XCTUnwrap(motion.first { $0.env == key })
            for value in choices {
                XCTAssertTrue(row.accepts(value))
                library.setLaunchOption(row, value, for: game.id)
                XCTAssertEqual(environment()[key], row.isDefault(value) ? nil : value)
                XCTAssertEqual(environment()["DM_PAD_MAP"], "A=B")
            }
        }
        for (key, bad) in [("DM_MOTION_AXES", "x,x,y"), ("DM_MOTION_GAIN", "nan"), ("DM_MOTION_GAIN", "1.01")] {
            game.launchOptions[key] = bad
            XCTAssertNil(game.launchEnvironment(rows)[key])
        }
        library.setLaunchOption(motion[0], "0", for: game.id)
        library.resetLaunchOptions(for: game.id)
        XCTAssertNil(environment()["DM_MOTION"])

        let player = root.appendingPathComponent("nxnative/\(game.titleID)")
        try FileManager.default.createDirectory(at: player, withIntermediateDirectories: true)
        try Data("DM_MOTION=1\nDM_MOTION_HID=0".utf8).write(to: dm.appendingPathComponent("env.txt"))
        try Data("DM_MOTION=0\nDM_MOTION=1".utf8).write(to: player.appendingPathComponent("env.txt"))
        try Data(#"{"settings":[{"env":"DM_MOTION_GAIN","kind":"range","label":"Gain","note":"","default":"0.25","min":0,"max":2,"step":0.1}]}"#.utf8).write(to: json)
        let updated = try XCTUnwrap(game.desktopSettings(repo: root.path, labels: { $0 }, support: root))
        XCTAssertEqual(updated.filter { $0.env == "DM_MOTION_GAIN" }.map(\.def), ["0.25"])
        XCTAssertTrue(updated.first { $0.env == "DM_MOTION_GAIN" }?.storeBacked == true)
        XCTAssertEqual(updated.first { $0.env == "DM_MOTION_HID" }?.def, "0")
        XCTAssertEqual(updated.first { $0.env == "DM_MOTION" }?.def, "0")
        XCTAssertNil(game.launchEnvironment(updated)["DM_MOTION"])
        game.launchOptions["DM_MOTION"] = "1"
        XCTAssertEqual(game.launchEnvironment(updated)["DM_MOTION"], "1")
    }

    func testHIDRejectsEmptyShortAndRepeatedReports() {
        for (model, id, length, start) in [(PassivePad.pro, 0x30, 49, 13), (.dualShock, 0x11, 78, 15), (.ultimate, 1, 34, 15)] {
            var bytes = [UInt8](repeating: 0, count: length)
            var stream = HIDStream(model: model)
            func live(_ data: [UInt8]) -> Bool {
                data.withUnsafeBufferPointer { stream.receive($0, at: 2) }
            }
            bytes[0] = UInt8(id)
            XCTAssertFalse(live(bytes))
            let silent = stream
            bytes[1] = 1
            bytes[start] = 1
            XCTAssertFalse(live(Array(bytes.dropLast())))
            XCTAssertTrue(live(bytes))
            if model == .pro { XCTAssertFalse(live(bytes)) }
            XCTAssertTrue(HIDStream.live([stream], model: model, controllers: 1, now: 2.1))
            XCTAssertFalse(HIDStream.live([stream], model: model, controllers: 2, now: 2.1))
            XCTAssertFalse(HIDStream.live([stream, silent], model: model, controllers: 1, now: 2.1))
            XCTAssertFalse(HIDStream.live([stream], model: model, controllers: 1, now: 2.31))
            XCTAssertTrue(bytes.withUnsafeBufferPointer { stream.receive($0, at: 3.1) })
            XCTAssertTrue(HIDStream.live([stream, silent], model: model, controllers: 1, now: 3.1))
            bytes[0] = 0xff
            XCTAssertFalse(live(bytes))
        }
    }
}
