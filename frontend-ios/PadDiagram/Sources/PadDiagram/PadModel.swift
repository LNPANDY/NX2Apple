import Foundation

/// Appearance only. The engine and menu bindings keep their own choice of position or label.
public enum PadModel: String, CaseIterable, Sendable {
    case xbox = "Xbox", dualShock = "DualShock 4", dualSense = "DualSense", pro = "Switch Pro"
    case joyCons = "Joy-Con", grip, generic, pro2 = "Switch 2 Pro", joyCons2 = "Joy-Con 2"

    public var playStation: Bool { self == .dualSense || self == .dualShock }
    public var split: Bool { self == .joyCons || self == .joyCons2 || self == .grip }
    public var backButtons: Bool { self == .pro2 || self == .joyCons2 }
    public var nintendo: Bool { self == .pro || self == .joyCons || backButtons }

    public static func match(vendor: Int? = nil, product: Int? = nil, name: String, category: String? = nil,
                             profile: PadModel? = nil, southLabel: String? = nil) -> PadModel {
        switch (vendor, product) {
        case (0x054c, 0x05c4), (0x054c, 0x09cc), (0x054c, 0x0ba0): return .dualShock
        case (0x054c, 0x0ce6), (0x054c, 0x0df2): return .dualSense
        case (0x057e, 0x2009): return .pro
        case (0x057e, 0x200e): return .joyCons
        case (0x045e, 0x028e), (0x045e, 0x02ea), (0x045e, 0x02fd), (0x045e, 0x0b00),
             (0x045e, 0x0b05), (0x045e, 0x0b13), (0x045e, 0x0b22): return .xbox
        default: break
        }
        // A grip may emulate an Xbox or PlayStation profile. Check the product before its compatibility mode.
        let text = [name, category ?? ""].map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }.joined(separator: " ")
        if ["backbone", "kishi", "gamesirg8", "gamesirx2", "gamesirx3", "gamesirx4", "galileog8", "turtlebeachatom"]
            .contains(where: text.contains) { return .grip }
        if text.contains("joycon2") { return .joyCons2 }
        if text.contains("joycon") { return .joyCons }
        if text.contains("switch2pro") || text.contains("procontroller2") { return .pro2 }
        if text.contains("dualshock") || text.contains("ps4") { return .dualShock }
        if text.contains("dualsense") || text.contains("ps5") { return .dualSense }
        if let profile { return profile }
        if text.contains("playstation") { return .dualSense }
        if text.contains("nintendo") || text.contains("switch") || text.contains("procontroller") { return .pro }
        if text.contains("xbox") || text.contains("xinput") { return .xbox }
        switch southLabel?.lowercased() {
        case "cross", "×", "✕", "xmark.circle", "xmark.circle.fill": return .dualSense
        case "b", "b.circle", "b.circle.fill": return .pro
        case "a", "a.circle", "a.circle.fill": return .xbox
        default: return .generic
        }
    }
}

/// Extra hardware is reported separately from the layout. Selecting a drawing cannot invent inputs.
public struct PadFeatures: Equatable, Sendable {
    public var model: PadModel
    /// GameController reports Nintendo inputs by printed name, even on grips in Switch mode.
    public var labelledFaces: Bool
    public var light: SIMD3<Float>?
    public var paddles: [String]
    public var pressed: Set<String> = []
    public var touches: [CGPoint] = []
    public var clicked = false

    public init(_ model: PadModel, light: SIMD3<Float>? = nil, paddles: [String] = []) {
        self.model = model
        labelledFaces = model.nintendo
        self.light = light
        self.paddles = paddles
    }
}

/// The choice belongs to this preview. Auto always resolves against the current device.
public struct DiagramChoice: Equatable, Sendable {
    public var override: PadModel?
    public var rear = false
    public init() {}

    public mutating func step(_ direction: Int) {
        let choices: [PadModel?] = [nil] + PadModel.allCases
        let index = choices.firstIndex(of: override) ?? 0
        override = choices[(index + direction + choices.count) % choices.count]
        rear = false
    }

    public func model(_ features: PadFeatures) -> PadModel { override ?? features.model }

    /// Changing the drawing keeps the connected pad's inputs. Switch 2 mappings have their own GL/GR rows.
    public func back(_ features: PadFeatures, mapping: Bool = true) -> [String] {
        if model(features).backButtons && (mapping || features.paddles.isEmpty) { return ["GR", "GL"] }
        return features.paddles
    }
}
