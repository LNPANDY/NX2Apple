import Foundation
import MotionInput
import ShellUI
import Testing
@testable import ShellHost

@MainActor @Suite struct MotionTests {
    @Test func perGameChoicesReachLaunchAndReset() async throws {
        let box = try Sandbox()
        let id = Fixtures.orbit
        let dir = try box.giveAppData()
        let own = dir.appendingPathComponent("env.txt")
        try box.write("DM_MOTION=0\nDM_PHONE_MOTION=0\nDM_MOTION_LOG=1\n", to: own)
        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher,
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("motion")))
        model.reload()
        func motion() throws -> SettingSection {
            try #require(model.details.first { $0.id == id }?.sections.first { $0.id == "Motion" })
        }
        #expect(try motion().rows.map(\.id) == ["DM_MOTION"])
        #expect(try motion().rows.first?.fromEnvFile == true)
        model.change(id, setting: "DM_MOTION", value: "1")
        #expect(try motion().rows.count == 4)
        #expect(try motion().motionPreview?.phone == "0")
        model.change(id, setting: "pad.swapAB", value: "on")
        for axes in ["x,-z,y", "x,z,-y", "x,y,z"] {
            model.change(id, setting: "DM_MOTION_AXES", value: axes)
            model.change(id, setting: "DM_MOTION_AXES", value: "x,x,z")
            model.change(id, setting: "DM_MOTION_ACC_SIGN", value: "-1")
            model.change(id, setting: "DM_MOTION_GAIN", value: "0.75")
            model.change(id, setting: "DM_MOTION_GAIN", value: "nan")
            await model.playNow(id)
            let env = try #require(launcher.launched.last?.environment)
            #expect(env["DM_MOTION"] == "1")
            #expect(env["DM_MOTION_AXES"] == axes)
            #expect(env["DM_MOTION_ACC_SIGN"] == "-1")
            #expect(env["DM_MOTION_GAIN"] == "0.75")
            #expect(env["DM_MOTION_HID"] == nil)
            #expect(env["DM_PAD_MAP"] != nil)
        }
        model.change(id, setting: "DM_MOTION", value: "0")
        await model.playNow(id)
        #expect(launcher.launched.last?.environment["DM_MOTION"] == "0")
        #expect(try motion().rows.count == 1)
        model.resetDefaults(id)
        await model.playNow(id)
        let env = try #require(launcher.launched.last?.environment)
        #expect(env["DM_MOTION"] == "1")
        #expect(env["DM_MOTION_GAIN"] == "0.5")
        #expect(env["DM_MOTION_ACC_SIGN"] == "1")
        #expect(env["DM_MOTION_AXES"] == "x,y,z")
        #expect(GameEnvFileSync.readOverrides(at: own) == ["DM_PHONE_MOTION": "0", "DM_MOTION_LOG": "1"])
    }

    @Test func previewFollowsSharedAndBundledDefaults() throws {
        let box = try Sandbox()
        let id = Fixtures.orbit
        let dir = try box.giveAppData()
        try box.write("DM_MOTION=0\nDM_PHONE_MOTION=0", to: box.games.appendingPathComponent("\(id)/DmGame.framework/dm/env.txt"))
        try box.write("DM_PHONE_MOTION=1", to: box.appData.deletingLastPathComponent().appendingPathComponent("env.txt"))
        try box.write("DM_PAD_PRESS_TO_JOIN=1", to: dir.appendingPathComponent("env.txt"))
        let model = ShellHostModel(config: box.config(), launcher: RecordingLauncher(),
                                   shellSettings: ShellSettingsStore(defaults: TestDefaults.make("motion")))
        model.reload()
        func preview() throws -> MotionPreview {
            try #require(model.details.first { $0.id == id }?.sections.first { $0.id == "Motion" }?.motionPreview)
        }
        #expect(try !preview().enabled)
        #expect(try preview().phone == "1")
        #expect(try !preview().padEligible)
        model.change(id, setting: "DM_MOTION", value: "1")
        #expect(try preview().enabled)
        model.resetDefaults(id)
        #expect(try !preview().enabled)
    }

    @Test func profileAndFilePrecedence() throws {
        let json = #"{"game":"0100000000010000","settings":[{"env":"DM_MOTION_GAIN","kind":"range","label":"Gain","note":"","default":"0.2","min":0,"max":2,"step":0.1}]}"#
        let profile = try LauncherProfile.parse(Data(json.utf8)).withMotion(["DM_MOTION": "0"])
        #expect(profile.settings.filter { $0.env == "DM_MOTION_GAIN" }.map(\.def) == ["0.2"])
        let store = GameSettingsStore(profile: profile, defaults: TestDefaults.make("motion"))
        #expect(store.values()["DM_MOTION"] == "0")
        #expect(store.set("DM_MOTION", to: "1"))
        #expect(store.savedValue(for: "DM_MOTION") == "1")
        var rig = try EngineLaunchPlanTests.Rig(environment: store.values())
        rig.game.builtInDefaultKeys = ["DM_MOTION_AXES", "DM_MOTION_ACC_SIGN", "DM_MOTION_GAIN"]
        try rig.box.write("DM_MOTION=0\nDM_MOTION_AXES=-x,z,y", to: rig.gdir.appendingPathComponent("env.txt"))
        try rig.box.write("DM_MOTION_GAIN=0.3\nDM_MOTION_ACC_SIGN=-1", to: rig.fw.appendingPathComponent("dm/env.txt"))
        let env = rig.plan(envFile: "DM_MOTION_GAIN=0.4").environment
        #expect(env["DM_MOTION"] == "1")
        #expect(env["DM_MOTION_AXES"] == "-x,z,y")
        #expect(env["DM_MOTION_GAIN"] == "0.4")
        #expect(env["DM_MOTION_ACC_SIGN"] == "-1")
    }

    @Test func invalidRatesCannotStartOrRefreshTheGyro() {
        var gyro = RotationActivity()
        let readings = [
            gyro.sample(.init(.nan, 0, 0), at: 0),
            gyro.sample(.zero, at: 0.1),
            gyro.sample(.init(0, .infinity, 0), at: 0.2),
            gyro.sample(.zero, at: 0.3),
            gyro.sample(.init(0, 0, 1), at: 0.4),
            gyro.sample(.init(0, 0, .nan), at: 0.5),
            gyro.sample(.init(0, 0, .nan), at: 0.8)
        ]
        #expect(readings == [false, false, false, false, true, true, false])
    }

    @Test func liveSourceRequiresReadingsAndRespectsOverrides() {
        var gyro = RotationActivity()
        let readings = [
            gyro.sample(.zero, at: 0),
            gyro.sample(.zero, acceleration: .init(0, 1, 0), at: 1),
            gyro.sample(.init(1, 0, 0), at: 2),
            gyro.sample(.init(1, 0, 0), at: 2.31),
            gyro.sample(.zero, at: 3),
            gyro.sample(.zero, acceleration: .init(0, 1, 0), at: 3.4)
        ]
        #expect(readings == [false, false, true, false, true, true])
        func pick(_ env: [String: String], gc: Bool = true, hid: Bool = true, phone: Bool = true) -> MotionSource {
            MotionPreview(env).source(controllerLive: gc, hidLive: hid, deviceLive: phone)
        }
        #expect(pick([:]) == .gameController)
        #expect(pick([:], gc: false) == .hid)
        #expect(pick(["DM_MOTION": "0"]) == .off)
        #expect(pick(["DM_MOTION_HID": "0"], gc: false, phone: false) == .none)
        #expect(pick(["DM_PHONE_MOTION": "1"]) == .device)
        #expect(pick(["DM_PHONE_MOTION": "1"], phone: false) == .none)
        #expect(pick(["DM_PHONE_MOTION": "0"], gc: false, hid: false) == .none)
        #expect(pick([:], gc: false, hid: false) == .device)
        #expect(pick(["DM_KBD_PLAYER": "own"], phone: false) == .none)
        #expect(pick(["DM_PAD_PRESS_TO_JOIN": "1"], phone: false) == .none)
        #expect(pick(["DM_PAD_PRESS_TO_JOIN": "1", "DM_PAD_MERGE": "1"]) == .gameController)
    }
}
