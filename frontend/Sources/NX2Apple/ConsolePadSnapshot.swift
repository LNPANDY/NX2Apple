import PadDiagram
import Foundation

/// A controller as GameController reports it, reduced to what the console mode shows. Tests build these instead of hardware.
/// What a controller reports about its battery.
enum PadBatteryState: Equatable { case unknown, discharging, charging, full }

/// What Identify can use on a controller, in the order it is tried: the player lights, the light bar, a rumble.
struct IdentifyPlan: Equatable {
    enum Action: Equatable { case playerLights, lightBar, rumble }
    static func actions(playerLights: Bool, lightBar: Bool, rumble: Bool) -> [Action] {
        (playerLights ? [.playerLights] : []) + (lightBar ? [.lightBar] : []) + (rumble ? [.rumble] : [])
    }
}

struct ConsolePadSnapshot: Equatable {
    var id: String
    var name: String
    var category: String?
    var playerIndex: Int?   // 1...4, nil when unset
    var battery: Double?
    var charging = false
    var canIdentify = true
    var features: PadFeatures?
    var kindOverride: ConsoleController.Kind? = nil

    /// The level to show, or nil when the controller has not really reported one. GameController gives 0 with an unknown state for a
    /// DualShock 4 over Bluetooth and before the first report, and some pads over USB report no battery or an unknown one: those are
    /// never guessed (no number, outline only). A paired Joy-Con (L/R) is worse: GameController leaves `batteryLevel` at its default
    /// 0 with `.discharging` and never updates it (a Pro Controller on the same Mac reports correctly), so that reading is treated
    /// as unknown rather than a false red 0%. Charging is a real state and shows the bolt, full is a level and does not.
    static func batteryReading(level: Double, state: PadBatteryState, category: String? = nil) -> (level: Double?, charging: Bool) {
        // Paired Joy-Con only: singles and every other pad keep an explicit empty battery as 0.
        if state == .discharging, level == 0, isPairedJoyCon(category) { return (nil, false) }
        switch state {
        case .unknown: return (nil, false)
        case .charging: return (level.isFinite ? min(max(level, 0), 1) : nil, true)   // the real level, with the bolt
        case .full: return (1, false)   // full says nothing about a cable (#1033): the full battery, no bolt
        case .discharging: return (level.isFinite ? min(max(level, 0), 1) : nil, false)
        }
    }

    /// Apple's merged Joy-Con pair (`Nintendo Switch Joy-Con (L/R)` and the same with no hyphen).
    static func isPairedJoyCon(_ category: String?) -> Bool {
        let c = (category ?? "").lowercased().replacingOccurrences(of: "-", with: "")
        return c.contains("joycon") && c.contains("l/r")
    }

    var controller: ConsoleController {
        let family = ConsoleGlyphs.Family(category: category)
        let c = (category ?? "").lowercased().replacingOccurrences(of: "-", with: "")
        let kind: ConsoleController.Kind
        if let kindOverride { kind = kindOverride }
        else if Self.isPairedJoyCon(category) { kind = .paired }
        else if c.contains("joycon") { kind = .gamepad }   // a lone Joy-Con half, not the merged L/R pair
        else if family == .nintendo { kind = .fullSize }
        else if family == .xbox { kind = .xbox }
        else { kind = .gamepad }
        return ConsoleController(id: id, name: name, player: playerIndex, kind: kind, battery: battery, charging: charging, canIdentify: canIdentify,
                                 features: features ?? PadFeatures(.match(name: name, category: category)))
    }
}
