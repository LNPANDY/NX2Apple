import CoreGraphics
import Foundation

/// A controller element the button test lights up, named by its place on an Xbox controller (GameController's names).
public enum PadElement: String, CaseIterable, Sendable {
    case a, b, x, y, leftBumper, rightBumper, leftTrigger, rightTrigger, leftStick, rightStick, view, menu, home, up, down, left, right
}

/// A controller's whole state for the button test: what is held, the sticks from -1 to 1 (up is positive) and the
/// triggers from 0 to 1. The host sends it only while the test is open.
public struct PadSnapshot: Equatable, Sendable {
    public var name: String
    public var features: PadFeatures
    public var pressed: Set<PadElement>
    public var leftStick: CGPoint
    public var rightStick: CGPoint
    public var leftTrigger: Double
    public var rightTrigger: Double
    public init(name: String = "", pressed: Set<PadElement> = [], leftStick: CGPoint = .zero, rightStick: CGPoint = .zero,
                leftTrigger: Double = 0, rightTrigger: Double = 0, features: PadFeatures? = nil) {
        self.features = features ?? PadFeatures(.match(name: name))
        self.name = name
        self.pressed = pressed
        self.leftStick = leftStick
        self.rightStick = rightStick
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
    }
}

extension PadElement {
    public var switchName: String? {
        switch self {
        case .b: "A"
        case .a: "B"
        case .y: "X"
        case .x: "Y"
        case .leftBumper: "L"
        case .rightBumper: "R"
        case .leftTrigger: "ZL"
        case .rightTrigger: "ZR"
        case .leftStick: "LS"
        case .rightStick: "RS"
        case .menu: "Plus"
        case .view: "Minus"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .home: nil
        }
    }

    /// The legend printed at this position in the live tester.
    public func label(on model: PadModel) -> String {
        if model.nintendo { return switchName ?? "" }
        switch self {
        case .a: return model.playStation ? "×" : "A"
        case .b: return model.playStation ? "○" : "B"
        case .x: return model.playStation ? "□" : "X"
        case .y: return model.playStation ? "△" : "Y"
        case .leftBumper: return model.playStation ? "L1" : "LB"
        case .rightBumper: return model.playStation ? "R1" : "RB"
        case .leftTrigger: return model.playStation ? "L2" : "LT"
        case .rightTrigger: return model.playStation ? "R2" : "RT"
        default: return switchName ?? ""
        }
    }
}
