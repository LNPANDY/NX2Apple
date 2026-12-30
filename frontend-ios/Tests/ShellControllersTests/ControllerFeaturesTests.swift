import GameController
import PadDiagram
import PadHardware
import XCTest

/// Supply only the aliases under test. A separate snapshot gives us writable, independent buttons.
private final class TestPad: GCXboxGamepad {
    var inputs: [String: GCControllerButtonInput] = [:]
    override var buttons: [String: GCControllerButtonInput] { inputs }
    var typed: [GCControllerButtonInput?] = [nil, nil, nil, nil]
    override var paddleButton1: GCControllerButtonInput? { typed[0] }
    override var paddleButton2: GCControllerButtonInput? { typed[1] }
    override var paddleButton3: GCControllerButtonInput? { typed[2] }
    override var paddleButton4: GCControllerButtonInput? { typed[3] }
}

private final class TestController: GCController {
    let pad = TestPad()
    override var extendedGamepad: GCExtendedGamepad? { pad }
    override var physicalInputProfile: GCPhysicalInputProfile { pad }
}

final class ControllerFeaturesTests: XCTestCase {
    private let controller = TestController()
    private let snapshot = GCController.withExtendedGamepad()
    private var pad: TestPad { controller.pad }
    private var inputs: GCExtendedGamepad { snapshot.extendedGamepad! }

    func testIndexedBackButtonsFollowPressAndReleaseWithoutRenumbering() {
        pad.inputs = [GCButtonElementName.backLeftButton(position: 0).rawValue: inputs.buttonA,
                      GCButtonElementName.backRightButton(position: 0).rawValue: inputs.buttonB,
                      GCButtonElementName.backLeftButton(position: 1).rawValue: inputs.buttonX,
                      GCButtonElementName.backRightButton(position: 1).rawValue: inputs.buttonY]
        let features = PadFeatures(controller: controller)
        XCTAssertEqual(features.paddles, ["BackL", "BackR", "BackL2", "BackR2"])
        inputs.buttonA.setValue(1)
        inputs.buttonY.setValue(1)
        let held = features.reading(pad)
        XCTAssertEqual(held.pressed, ["BackL", "BackR2"])
        inputs.buttonA.setValue(0)
        inputs.buttonY.setValue(0)
        XCTAssertTrue(held.reading(pad).pressed.isEmpty)

        pad.inputs = [GCButtonElementName.backRightButton(position: 1).rawValue: inputs.buttonY]
        XCTAssertEqual(PadFeatures(controller: controller).paddles, ["BackR2"])
        XCTAssertTrue(held.reading(GCController.withMicroGamepad().physicalInputProfile).paddles.isEmpty)
    }

    func testXboxNamesWinOverTypedFallbacksAndOtherAliases() {
        pad.typed = [inputs.buttonA, inputs.buttonB, inputs.buttonX, inputs.buttonY]
        let typed = PadFeatures(controller: controller)
        XCTAssertEqual(typed.paddles, ["P1", "P2", "P3", "P4"])
        inputs.buttonA.setValue(1)
        inputs.buttonX.setValue(1)
        XCTAssertEqual(typed.reading(pad).pressed, ["P1", "P3"])

        pad.inputs = [GCInputXboxPaddleOne: inputs.buttonB, GCInputXboxPaddleFour: inputs.buttonB,
                      GCButtonElementName.backLeftButton(position: 0).rawValue: inputs.buttonB,
                      GCInputDualShockTouchpadButton: inputs.buttonB]
        let features = PadFeatures(controller: controller)
        XCTAssertEqual(features.paddles, ["P1", "P3"])
        XCTAssertEqual(features.reading(pad).pressed, ["P3"])
        inputs.buttonB.setValue(1)
        let held = features.reading(pad)
        XCTAssertEqual(held.pressed, ["P1", "P3"])
        XCTAssertFalse(held.clicked)
    }

    func testStandardButtonsHomeAndShareTakePrecedence() {
        let ordinary = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.leftShoulder, pad.rightShoulder,
                        pad.leftTrigger, pad.rightTrigger, pad.leftThumbstickButton, pad.rightThumbstickButton,
                        pad.buttonMenu, pad.buttonOptions, pad.buttonHome, pad.dpad.left, pad.dpad.right,
                        pad.dpad.up, pad.dpad.down, inputs.buttonA]
        inputs.buttonA.setValue(1)
        for button in ordinary.compactMap({ $0 }) {
            pad.inputs = [GCInputButtonShare: inputs.buttonA, GCInputXboxPaddleTwo: button,
                          GCButtonElementName.backRightButton(position: 1).rawValue: button,
                          GCInputDualShockTouchpadButton: button]
            let features = PadFeatures(controller: controller)
            XCTAssertTrue(features.paddles.isEmpty)
            XCTAssertTrue(features.reading(pad).pressed.isEmpty)
            XCTAssertFalse(features.reading(pad).clicked)
        }
        pad.inputs = [GCInputDualShockTouchpadButton: inputs.buttonA]
        XCTAssertTrue(PadFeatures(controller: controller).reading(pad).clicked)
    }

    #if os(macOS)
    func testWheelShiftersAreNotGamepadBackButtons() {
        pad.inputs = [GCInputLeftPaddle: inputs.buttonA, GCInputRightPaddle: inputs.buttonB]
        inputs.buttonA.setValue(1)
        let features = PadFeatures(controller: controller)
        XCTAssertTrue(features.paddles.isEmpty)
        XCTAssertTrue(features.reading(pad).pressed.isEmpty)
    }
    #endif
}
