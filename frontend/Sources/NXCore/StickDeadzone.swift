import Foundation

/// The stick deadzones of the Controls settings (#1025): "Use custom deadzones", then a left and a right stick in whole percent of the
/// travel (0 to 50). Off keeps the engine's backend default (10% radial deadzone for GameController). On, the launcher starts
/// the game with explicit `DM_STICK_DEADZONE_L` and `DM_STICK_DEADZONE_R` (including `"0"` to disable the host deadzone).
package struct StickDeadzoneSettings: Codable, Equatable, Sendable {
    package static let range = 0...50
    /// What the engine applies to GameController sticks when unset (`STICK_DEADZONE_GC_DEFAULT` = 10%).
    package static let engineDefault = 0

    package var custom: Bool
    package var left: Int
    package var right: Int

    package init(custom: Bool = false, left: Int = engineDefault, right: Int = engineDefault) {
        self.custom = custom
        self.left = Self.clamp(left)
        self.right = Self.clamp(right)
    }

    package static func clamp(_ percent: Int) -> Int { min(max(percent, range.lowerBound), range.upperBound) }

    /// The launch environment. Empty while custom deadzones are off (keeping upstream's default 10% GameController deadzone);
    /// when custom is on, emits both `DM_STICK_DEADZONE_L` and `DM_STICK_DEADZONE_R` explicitly (including `"0"` to turn off deadzone).
    package var environment: [String: String] {
        guard custom else { return [:] }
        return [
            "DM_STICK_DEADZONE_L": String(left),
            "DM_STICK_DEADZONE_R": String(right),
        ]
    }

    /// Back to the engine's behaviour: custom off and both sticks at the default.
    package static let reset = StickDeadzoneSettings()
    package var isDefault: Bool { self == Self.reset }

    /// What the engine does to a stick position (x and y in -1...1): the same radial rescale as dm/host/stick_deadzone.h, so the preview shows
    /// the real output. Inside the deadzone the stick reads centred, outside it the rest of the travel is spread over the full range,
    /// and a square-range diagonal beyond a full radius is left alone.
    package static func output(x: Double, y: Double, percent: Int) -> (x: Double, y: Double) {
        guard percent > 0 else { return (x, y) }
        let dz = Double(percent) / 100, radius = (x * x + y * y).squareRoot()
        if radius <= dz { return (0, 0) }
        if radius >= 1 { return (x, y) }
        let scale = (radius - dz) / ((1 - dz) * radius)
        return (max(-1, min(1, x * scale)), max(-1, min(1, y * scale)))
    }
}
