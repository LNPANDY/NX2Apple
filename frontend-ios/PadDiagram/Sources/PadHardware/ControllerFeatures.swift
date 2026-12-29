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
        let buttons = controller.physicalInputProfile.buttons
        var keys = [GCInputXboxPaddleOne, GCInputXboxPaddleTwo, GCInputXboxPaddleThree, GCInputXboxPaddleFour]
        #if os(macOS)
        keys += [GCInputLeftPaddle, GCInputRightPaddle]
        #endif
        var seen = Set<ObjectIdentifier>()
        for (i, key) in keys.enumerated() {
            guard let input = buttons[key], seen.insert(ObjectIdentifier(input)).inserted else { continue }
            paddles.append(["P1", "P2", "P3", "P4", "L", "R"][i])
        }
    }

    public func reading(_ pad: GCPhysicalInputProfile) -> Self {
        var result = self
        result.pressed.removeAll()
        let buttons = pad.buttons
        let keys = [GCInputXboxPaddleOne, GCInputXboxPaddleTwo, GCInputXboxPaddleThree, GCInputXboxPaddleFour]
        for (index, key) in keys.enumerated() where buttons[key]?.isPressed == true {
            result.pressed.insert("P\(index + 1)")
        }
        #if os(macOS)
        if buttons[GCInputLeftPaddle]?.isPressed == true { result.pressed.insert("L") }
        if buttons[GCInputRightPaddle]?.isPressed == true { result.pressed.insert("R") }
        #endif
        result.clicked = buttons[GCInputDualShockTouchpadButton]?.isPressed == true
        result.touches = [GCInputDualShockTouchpadOne, GCInputDualShockTouchpadTwo].compactMap {
            guard let position = pad.dpads[$0] else { return nil }
            let point = CGPoint(x: Double(position.xAxis.value), y: Double(position.yAxis.value))
            return point == .zero ? nil : point
        }
        return result
    }
}
