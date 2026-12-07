import Foundation

/// How Mac keyboards map to Switch players (`DM_KBD_PLAYER`, Mac only).
/// Saved in UserDefaults and passed at Play unless overridden by "All controllers are player 1" or a game's own choice.
package enum KeyboardPlayerMode: String, CaseIterable, Equatable, Sendable {
    case shared = "default"
    case separate = "separate"
    case perKeyboard = "each"

    package static let defaultsKey = "keyboardPlayerMode"

    /// Value passed in `DM_KBD_PLAYER`, or nil for the engine default (`shared`).
    package var envValue: String? {
        switch self {
        case .shared: return nil
        case .separate: return "separate"
        case .perKeyboard: return "each"
        }
    }

    /// Segment label key, shared with per-game `DM_KBD_PLAYER` options.
    package var labelKey: String {
        switch self {
        case .shared: return "launch.opt.DM_KBD_PLAYER.default"
        case .separate: return "launch.opt.DM_KBD_PLAYER.separate"
        case .perKeyboard: return "launch.opt.DM_KBD_PLAYER.each"
        }
    }

    /// Dynamic description key shown under the Keyboard mode row in Settings > Controls.
    package var noteKey: String {
        switch self {
        case .shared: return "controls.kbdMode.note.shared"
        case .separate: return "controls.kbdMode.note.separate"
        case .perKeyboard: return "controls.kbdMode.note.perKeyboard"
        }
    }

    /// Parses a stored UserDefaults or environment string, falling back to `.shared`.
    package static func from(stored: String?) -> KeyboardPlayerMode {
        guard let raw = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .shared
        }
        return KeyboardPlayerMode(rawValue: raw) ?? .shared
    }
}
