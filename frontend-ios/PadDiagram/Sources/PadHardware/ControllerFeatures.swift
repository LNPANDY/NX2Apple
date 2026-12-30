import GameController
import PadDiagram

extension PadFeatures {
    /// Read the profile already owned by the adapter. No new handlers or changes to the device's light.
    public init(controller: GCController) {
        let gamepad = controller.extendedGamepad
        let profile: PadModel? = switch gamepad {
        case is GCDualSenseGamepad: .dualSense
        case is GCDualShockGamepad: .dualShock
        case is GCXboxGamepad: .xbox
        default: nil
        }
        let model = PadModel.match(name: controller.vendorName ?? "", category: controller.productCategory,
                                   profile: profile, southLabel: gamepad?.buttonA.sfSymbolsName ?? gamepad?.buttonA.localizedName)
        self.init(model)
        // Match the engine's pad_apple.h even if the device name suggests a different housing.
        labelledFaces = controller.productCategory == "Switch Pro Controller" || controller.productCategory.contains("Joy-Con")
        light = controller.light.map { SIMD3($0.color.red, $0.color.green, $0.color.blue) }
        readButtons(gamepad, live: false)
    }

    public func reading(_ pad: GCPhysicalInputProfile) -> Self {
        var result = self
        result.readButtons(pad as? GCExtendedGamepad, live: true)
        result.touches = [GCInputDualShockTouchpadOne, GCInputDualShockTouchpadTwo].compactMap {
            guard let position = pad.dpads[$0] else { return nil }
            let point = CGPoint(x: Double(position.xAxis.value), y: Double(position.yAxis.value))
            return point == .zero ? nil : point
        }
        return result
    }

    /// Match pad_apple.h by button identity. Mapping previews need the names, only Button Test reads presses.
    private mutating func readButtons(_ pad: GCExtendedGamepad?, live: Bool) {
        paddles.removeAll()
        pressed.removeAll()
        clicked = false
        guard let pad else { return }

        let buttons = pad.buttons
        let xbox = pad as? GCXboxGamepad
        let ordinary = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY,
                        pad.leftShoulder, pad.rightShoulder, pad.leftTrigger, pad.rightTrigger,
                        pad.leftThumbstickButton, pad.rightThumbstickButton, pad.buttonMenu, pad.buttonOptions,
                        pad.dpad.left, pad.dpad.right, pad.dpad.up, pad.dpad.down,
                        pad.buttonHome, buttons[GCInputButtonShare] ?? xbox?.buttonShare]
        var seen = Set(ordinary.compactMap { $0.map(ObjectIdentifier.init) })
        func add(_ name: String, _ button: GCControllerButtonInput?) {
            guard let button, seen.insert(ObjectIdentifier(button)).inserted else { return }
            paddles.append(name)
            if live && button.isPressed { pressed.insert(name) }
        }

        add("P1", buttons[GCInputXboxPaddleOne] ?? xbox?.paddleButton1)
        add("P2", buttons[GCInputXboxPaddleTwo] ?? xbox?.paddleButton2)
        add("P3", buttons[GCInputXboxPaddleThree] ?? xbox?.paddleButton3)
        add("P4", buttons[GCInputXboxPaddleFour] ?? xbox?.paddleButton4)
        // GCInputLeftPaddle and GCInputRightPaddle are racing-wheel shifters.
        if #available(macOS 14.4, iOS 17.4, tvOS 17.4, visionOS 1.1, *) {
            add("BackL", buttons[GCButtonElementName.backLeftButton(position: 0).rawValue])
            add("BackR", buttons[GCButtonElementName.backRightButton(position: 0).rawValue])
            add("BackL2", buttons[GCButtonElementName.backLeftButton(position: 1).rawValue])
            add("BackR2", buttons[GCButtonElementName.backRightButton(position: 1).rawValue])
        }

        if live, let click = buttons[GCInputDualShockTouchpadButton]
            ?? (pad as? GCDualSenseGamepad)?.touchpadButton ?? (pad as? GCDualShockGamepad)?.touchpadButton {
            clicked = !seen.contains(ObjectIdentifier(click)) && click.isPressed
        }
    }
}
