import XCTest
import AppKit
import GameController
@testable import NX2Apple
@testable import NXCore

@MainActor final class HIDGamepadTests: IsolatedDefaultsTestCase {
    private func send(_ state: HIDPadState, id: String = "hid-test", source: HIDGamepads) {
        NotificationCenter.default.post(name: .hidPadInput, object: source,
                                        userInfo: ["input": HIDGamepads.Input(id: id, state: state)])
    }

    private func drain() async { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }

    private func pressed(_ usage: Int) -> HIDPadState {
        var state = HIDPadState()
        _ = state.update(page: 9, usage: usage, value: 1, min: 0, max: 1)
        return state
    }

    func testHIDButtonsUseExistingLauncherActionsOncePerPress() async {
        let source = HIDGamepads(observeSystem: false)
        let pad = LauncherGamepad(hid: source, observeSystem: false, appIsActive: { true })
        var actions: [LauncherGamepad.Action] = []
        pad.perform = { actions.append($0) }
        defer { pad.deactivate() }
        let expected: [(Int, LauncherGamepad.Action)] = [(1, .a), (2, .b), (4, .x), (5, .y), (7, .l), (8, .r),
                                                        (12, .plus), (11, .select)]
        for (usage, action) in expected {
            send(pressed(usage), source: source)
            send(pressed(usage), source: source)
            await drain()
            XCTAssertEqual(actions.last, action)
            send(HIDPadState(), source: source)
            await drain()
        }
        XCTAssertEqual(actions, expected.map(\.1))
    }

    func testHatAndLeftStickMoveTheMenus() async {
        let source = HIDGamepads(observeSystem: false)
        let pad = LauncherGamepad(hid: source, observeSystem: false, appIsActive: { true })
        var actions: [LauncherGamepad.Action] = []
        pad.perform = { actions.append($0) }
        defer { pad.deactivate() }
        var right = HIDPadState()
        _ = right.update(page: 1, usage: 0x39, value: 2, min: 0, max: 7)
        send(right, source: source)
        await drain()
        XCTAssertEqual(actions.last, .right)
        var up = HIDPadState()
        _ = up.update(page: 1, usage: 0x30, value: 128, min: 0, max: 255)
        _ = up.update(page: 1, usage: 0x31, value: 0, min: 0, max: 255)
        send(HIDPadState(), source: source)   // the hat is back to neutral first
        await drain()
        send(up, source: source)
        await drain()
        XCTAssertEqual(actions.last, .up, "a pushed-up left stick reads up: HID y is inverted")
        var down = HIDPadState()
        _ = down.update(page: 1, usage: 0x31, value: 255, min: 0, max: 255)
        send(down, source: source)
        await drain()
        XCTAssertEqual(actions.last, .down)
        XCTAssertEqual(actions.filter { $0 == .up }.count, 1)
    }

    func testCaptureUsesSameControllerIDAsInventory() async {
        let source = HIDGamepads(observeSystem: false)
        let pad = LauncherGamepad(hid: source, observeSystem: false, appIsActive: { true })
        var captured: String?
        var actions = 0
        pad.perform = { _ in actions += 1 }
        pad.capture = { id, _ in captured = id; return true }
        defer { pad.deactivate() }
        send(pressed(1), source: source)
        await drain()
        XCTAssertEqual(captured, "hid-test")
        XCTAssertEqual(actions, 0)
    }

    func testHIDSnapshotJoinsAndLeavesTheConsoleInventory() {
        var hid = [ConsolePadSnapshot(id: "hid-test", name: "8BitDo Ultimate 2C Wireless", category: "Xbox", playerIndex: nil,
                                      battery: nil, canIdentify: false)]
        let library = GameLibrary(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
        let driver = LiveConsoleDriver(library: library, controls: ControlLayout(defaults: testDefaults), repo: { "" },
                                       lang: { .en }, labels: { L10n.string($0, .en) }, pads: { [] },
                                       steamPads: { [] }, hidPads: { hid }, observeSystem: false)
        XCTAssertEqual(driver.state.controllers.map(\.id), ["hid-test"])
        XCTAssertEqual(driver.state.controllers[0].name, "8BitDo Ultimate 2C Wireless")
        XCTAssertFalse(driver.state.controllers[0].canIdentify)
        hid = []
        driver.refreshControllers(announce: false)
        XCTAssertTrue(driver.state.controllers.isEmpty)
    }

    /// "Joy-Con (L)" is not a substring of "Joy-Con (L/R)", so a plain name match would let HID list both halves next to the
    /// merged pair as Xbox pads. A listed L/R pair must cover the physical halves.
    func testJoyConHalvesAreCoveredByAListedPair() {
        let pair: [(vendor: String?, category: String)] = [(vendor: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)")]
        XCTAssertTrue(HIDGamepads.coveredByGameController(productName: "Joy-Con (L)", controllers: pair))
        XCTAssertTrue(HIDGamepads.coveredByGameController(productName: "Joy-Con (R)", controllers: pair))
        XCTAssertTrue(HIDGamepads.coveredByGameController(productName: "Joy-Con (L/R)", controllers: pair), "the pair itself")
        XCTAssertFalse(HIDGamepads.coveredByGameController(productName: "Joy-Con (L)", controllers: [(vendor: "Pro Controller", category: "Switch Pro Controller")]))
        XCTAssertFalse(HIDGamepads.coveredByGameController(productName: "8BitDo Ultimate 2C Wireless", controllers: pair))
        XCTAssertEqual(HIDGamepads.category(forProductName: "Joy-Con (L)"), "Joy-Con (L)")
        XCTAssertEqual(HIDGamepads.category(forProductName: "8BitDo Ultimate 2C Wireless"), "Xbox")
    }

    /// When HID wrongly listed the halves, the console inventory kept the pair and showed two Xbox-labelled Joy-Cons.
    /// The driver now drops covered HID rows even if the raw reader still holds them.
    func testPairedJoyConHidesHIDHalvesFromTheConsoleInventory() {
        let pads = [ConsolePadSnapshot(id: "pair", name: "Joy-Con (L/R)", category: "Nintendo Switch Joy-Con (L/R)", playerIndex: 1)]
        let hid = [
            ConsolePadSnapshot(id: "hid-l", name: "Joy-Con (L)", category: HIDGamepads.category(forProductName: "Joy-Con (L)"),
                               playerIndex: nil, battery: nil, canIdentify: false),
            ConsolePadSnapshot(id: "hid-r", name: "Joy-Con (R)", category: HIDGamepads.category(forProductName: "Joy-Con (R)"),
                               playerIndex: nil, battery: nil, canIdentify: false),
        ]
        XCTAssertEqual(hid.map { $0.controller.kind }, [.gamepad, .gamepad], "lone halves are not Xbox and not the paired kind")
        XCTAssertEqual(pads[0].controller.kind, .paired)
        let library = GameLibrary(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
        let driver = LiveConsoleDriver(library: library, controls: ControlLayout(defaults: testDefaults), repo: { "" },
                                       lang: { .en }, labels: { L10n.string($0, .en) }, pads: { pads },
                                       steamPads: { [] }, hidPads: { hid }, observeSystem: false)
        XCTAssertEqual(driver.state.controllers.map(\.name), ["Joy-Con (L/R)"])
        XCTAssertEqual(driver.state.controllers.map(\.kind), [.paired])
    }

    func testRemovedHIDPadClearsHeldButtons() async {
        let source = HIDGamepads(observeSystem: false)
        var active = false
        let pad = LauncherGamepad(hid: source, observeSystem: false, appIsActive: { active })
        var actions: [LauncherGamepad.Action] = []
        pad.perform = { actions.append($0) }
        defer { pad.deactivate() }
        send(pressed(15), source: source)
        active = true   // Even activation before the queued callback must not replay background input.
        await drain()
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(actions.isEmpty)
        NotificationCenter.default.post(name: .hidPadsChanged, object: source, userInfo: ["removed": "hid-test"])
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(actions.isEmpty, "a queued press must not outlive its device")
        send(pressed(1), source: source)
        await drain()
        XCTAssertEqual(actions, [.a], "reconnect starts with fresh edges")
    }

    /// Switch Pro Controller (NS mode) report 0x30: buttons by label, L/R, +/−, the D-pad hat and 12-bit sticks.
    func testSwitchProReport30DecodesButtonsSticksAndHat() {
        var r = [UInt8](repeating: 0, count: 64)
        r[0] = 0x30; r[2] = 0x91; r[4] = 0x80   // idle: charging-grip bit set, sticks centered
        r[7] = 0xF8; r[8] = 0x7F; r[10] = 0xF8; r[11] = 0x7F
        let idle = HIDGamepads.proState(fromReport: r, length: 64)
        XCTAssertNotNil(idle)
        XCTAssertFalse(idle!.a || idle!.b || idle!.x || idle!.y || idle!.l || idle!.r || idle!.start || idle!.back)
        XCTAssertEqual(idle!.hat, -1)
        XCTAssertEqual(idle!.lx, 0); XCTAssertEqual(idle!.ly, 0)
        // A (right), B (bottom), X (top), Y (left), R (byte 3 bit 6), L (byte 5 bit 6), + and −, D-pad up (hat 0),
        // left stick fully right (0xFFF, 0x800)
        r[3] = 0x08 | 0x04 | 0x02 | 0x01 | 0x40
        r[4] = 0x80 | 0x02 | 0x01
        r[5] = 0x40 | 0x02   // L, D-pad up bit (0x02)
        r[6] = 0xFF; r[7] = 0x0F; r[8] = 0x80
        let s = HIDGamepads.proState(fromReport: r, length: 49)!
        XCTAssertTrue(s.a && s.b && s.x && s.y && s.l && s.r && s.start && s.back)
        XCTAssertEqual(s.hat, 0)
        XCTAssertEqual(s.dpadY, 1)
        XCTAssertGreaterThan(s.lx, 0.9)
        XCTAssertEqual(s.ly, 0, accuracy: 0.001)
        r[0] = 0x3F
        XCTAssertNil(HIDGamepads.proState(fromReport: r, length: 64), "only report 0x30")
        r[0] = 0x30
        XCTAssertNil(HIDGamepads.proState(fromReport: r, length: 8), "short report")
        XCTAssertEqual(HIDGamepads.category(forProductName: "Pro Controller"), "Switch Pro Controller")
    }

    func testGlyphsFallBackToXboxWhenOnlyAnHIDPadIsConnected() {
        let hidGlyphs = ConsoleGlyphs.fallback(steamConnected: true)
        XCTAssertEqual(hidGlyphs.family, .xbox)
        let inputs = Diagnostics.Inputs(appVersion: "test", macOS: "test", chip: "test", repoPath: "", python: "", dotnet: "",
                                        controllers: ["HID fallback manager: not started", "HID fallback active: 0"])
        let report = Diagnostics.report(inputs)
        XCTAssertTrue(report.contains("HID fallback active: 0"))
    }

    func testThirdPartySwitchProStickCalibrationAndGameControllerYield() {
        func makeReport(lx: Int, ly: Int) -> [UInt8] {
            var r = [UInt8](repeating: 0, count: 64)
            r[0] = 0x30
            r[6] = UInt8(lx & 0xFF)
            r[7] = UInt8(((lx >> 8) & 0x0F) | ((ly & 0x0F) << 4))
            r[8] = UInt8((ly >> 4) & 0xFF)
            r[9] = 0x00; r[10] = 0x08; r[11] = 0x80
            return r
        }

        // Simulate a third-party Pro controller whose rest center sits at (2320, 1780) and whose left/up travel is smaller.
        let rest = makeReport(lx: 2320, ly: 1780)
        let pushLeft = makeReport(lx: 1400, ly: 1780)
        let pushUp = makeReport(lx: 2320, ly: 2680)

        // Control: fixed 2048/1500 decoding misses the -0.5 left threshold for this pad.
        let fixedLeft = HIDGamepads.proState(fromReport: pushLeft, length: pushLeft.count)!
        XCTAssertGreaterThan(fixedLeft.lx, -0.5)

        var cal = HIDGamepads.ProStickSet()
        let calibratedRest = HIDGamepads.proState(fromReport: rest, length: rest.count, calibration: &cal)!
        XCTAssertEqual(calibratedRest.lx, 0, accuracy: 0.001)
        XCTAssertEqual(calibratedRest.ly, 0, accuracy: 0.001)

        let calibratedLeft = HIDGamepads.proState(fromReport: pushLeft, length: pushLeft.count, calibration: &cal)!
        XCTAssertLessThan(calibratedLeft.lx, -0.5, "calibrated left push must cross the launcher navigation threshold")
        let calibratedUp = HIDGamepads.proState(fromReport: pushUp, length: pushUp.count, calibration: &cal)!
        XCTAssertGreaterThan(calibratedUp.ly, 0.5, "calibrated up push must cross the launcher navigation threshold")

        let source = HIDGamepads(observeSystem: false)
        XCTAssertTrue(source.yieldProControllerIfActive(named: "Pro Controller"))
    }
}
