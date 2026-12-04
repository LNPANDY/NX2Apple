import Foundation

/// Physical keyboard bindings in `engine/dm/host/input_map.h` / `DmGamepad.m` order (`DM_KEYMAP`).
/// Uses macOS virtual key codes (`0...127`), rejecting modifier-only key codes (`54...63`), or `"none"` to unbind.
public struct KeyMap: Equatable, Sendable {
    public static let functions: [String] = [
        "A", "B", "X", "Y", "LS", "RS", "L", "R", "ZL", "ZR", "Plus", "Minus",
        "Left", "Up", "Right", "Down",
        "LUp", "LDown", "LLeft", "LRight",
        "RUp", "RDown", "RLeft", "RRight",
        "SL", "SR", "Shake",
    ]

    public static let defaultKeys: [String: Int] = [
        "A": 38, "B": 40, "X": 32, "Y": 34,
        "LS": 3, "RS": 5,
        "L": 12, "R": 14, "ZL": 6, "ZR": 8,
        "Plus": 36, "Minus": 48,
        "Left": 123, "Up": 126, "Right": 124, "Down": 125,
        "LUp": 13, "LDown": 1, "LLeft": 0, "LRight": 2,
        "SL": 33, "SR": 30,
        "Shake": 49,
    ]

    /// macOS virtual key codes 54...63 are modifier-only keys rejected by `input_map.h` (`key_code_modifier`).
    public static let modifierKeyCodes = 54...63

    /// Sparse overrides: function name -> `"none"` or decimal keyCode string `"0"..."127"`.
    /// Only functions differing from `defaultValue(for:)` are stored in global `KeyMap`.
    public private(set) var entries: [String: String]

    public init(_ entries: [String: String] = [:]) {
        let valid = Self.validated(entries)
        self.entries = valid.filter { key, value in value != Self.defaultValue(for: key) }
    }

    public static func isValidKeyCode(_ code: Int) -> Bool {
        code >= 0 && code < 128 && !modifierKeyCodes.contains(code)
    }

    public static func isValidTarget(_ value: String) -> Bool {
        if value.lowercased() == "none" { return true }
        guard !value.isEmpty, value.utf8.count <= 3,
              value.utf8.allSatisfy({ (48...57).contains($0) }),
              let code = Int(value) else { return false }
        return isValidKeyCode(code)
    }

    public static func normalizedTarget(_ value: String) -> String? {
        if value.lowercased() == "none" { return "none" }
        guard !value.isEmpty, value.utf8.count <= 3,
              value.utf8.allSatisfy({ (48...57).contains($0) }),
              let code = Int(value), isValidKeyCode(code) else { return nil }
        return String(code)
    }

    public static func defaultValue(for function: String) -> String {
        defaultKeys[function].map(String.init) ?? "none"
    }

    /// Game overrides retain explicit default values so a per-game entry can restore default over a global remap.
    public static func validated(_ entries: [String: String]) -> [String: String] {
        var clean: [String: String] = [:]
        for (fn, raw) in entries where functions.contains(fn) {
            if let norm = normalizedTarget(raw) {
                clean[fn] = norm
            }
        }
        return clean
    }

    public func binding(for function: String) -> String {
        entries[function] ?? Self.defaultValue(for: function)
    }

    public var isDefault: Bool { entries.isEmpty }

    public var envValue: String? {
        let pairs = Self.functions.compactMap { fn in entries[fn].map { "\(fn)=\($0)" } }
        return pairs.isEmpty ? nil : pairs.joined(separator: ",")
    }

    /// Assigns `target` (`"none"` or decimal keyCode) to `function`, enforcing exclusive key ownership just like `input_map.h`:
    /// any other function currently holding that keyCode becomes `"none"`.
    public mutating func set(_ function: String, to target: String) {
        guard Self.functions.contains(function), let norm = Self.normalizedTarget(target) else { return }
        if norm != "none" {
            for other in Self.functions where other != function && binding(for: other) == norm {
                let otherDefault = Self.defaultValue(for: other)
                if otherDefault == "none" {
                    entries.removeValue(forKey: other)
                } else {
                    entries[other] = "none"
                }
            }
        }
        if norm == Self.defaultValue(for: function) {
            entries.removeValue(forKey: function)
        } else {
            entries[function] = norm
        }
    }

    /// Merges global bindings with sparse per-game overrides, applying game overrides in canonical order with exclusive ownership.
    public static func merged(global: KeyMap, game: [String: String]) -> KeyMap {
        var combined = global
        let cleanGame = validated(game)
        for fn in functions {
            if let overrideValue = cleanGame[fn] {
                combined.set(fn, to: overrideValue)
            }
        }
        return combined
    }

    /// Function groups presented on the keyboard mapping screen (all 27 functions).
    public static var groups: [(title: String, functions: [String])] {
        [
            (ShellStrings.text("Face and shoulder buttons"), ["A", "B", "X", "Y", "L", "R", "ZL", "ZR", "Plus", "Minus", "LS", "RS"]),
            (ShellStrings.text("D-pad and left stick"), ["Up", "Down", "Left", "Right", "LUp", "LDown", "LLeft", "LRight"]),
            (ShellStrings.text("Right stick"), ["RUp", "RDown", "RLeft", "RRight"]),
            (ShellStrings.text("Joy-Con and motion"), ["SL", "SR", "Shake"]),
        ]
    }

    /// Localized display label for each of the 27 engine keyboard functions.
    public static func functionLabel(_ function: String) -> String {
        switch function {
        case "Plus": return "+"
        case "Minus": return "−"
        case "LS": return ShellStrings.text("Left stick press")
        case "RS": return ShellStrings.text("Right stick press")
        case "Left": return ShellStrings.text("D-pad left")
        case "Up": return ShellStrings.text("D-pad up")
        case "Right": return ShellStrings.text("D-pad right")
        case "Down": return ShellStrings.text("D-pad down")
        case "LUp": return ShellStrings.text("Left stick up")
        case "LDown": return ShellStrings.text("Left stick down")
        case "LLeft": return ShellStrings.text("Left stick left")
        case "LRight": return ShellStrings.text("Left stick right")
        case "RUp": return ShellStrings.text("Right stick up")
        case "RDown": return ShellStrings.text("Right stick down")
        case "RLeft": return ShellStrings.text("Right stick left")
        case "RRight": return ShellStrings.text("Right stick right")
        case "SL": return "SL"
        case "SR": return "SR"
        case "Shake": return ShellStrings.text("Shake")
        default: return function
        }
    }

    /// Friendly display name for a binding value (`"none"` or decimal macOS virtual key code `0...127`).
    public static func keyLabel(_ value: String) -> String {
        if value.lowercased() == "none" { return ShellStrings.text("None") }
        guard let code = Int(value), isValidKeyCode(code) else { return ShellStrings.text("None") }
        return keyCodeName(code)
    }

    public static func keyCodeName(_ code: Int) -> String {
        switch code {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return ShellStrings.text("Return")
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return "Semicolon"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return ShellStrings.text("Tab")
        case 49: return ShellStrings.text("Space")
        case 50: return "`"
        case 51: return ShellStrings.text("Delete")
        case 53: return ShellStrings.text("Escape")
        case 65: return "Keypad ."
        case 67: return "Keypad *"
        case 69: return "Keypad +"
        case 71: return "Clear"
        case 75: return "Keypad /"
        case 76: return "Keypad Enter"
        case 78: return "Keypad -"
        case 81: return "Keypad ="
        case 82: return "Keypad 0"
        case 83: return "Keypad 1"
        case 84: return "Keypad 2"
        case 85: return "Keypad 3"
        case 86: return "Keypad 4"
        case 87: return "Keypad 5"
        case 88: return "Keypad 6"
        case 89: return "Keypad 7"
        case 91: return "Keypad 8"
        case 92: return "Keypad 9"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 115: return "Home"
        case 116: return "Page Up"
        case 117: return "Forward Delete"
        case 118: return "F4"
        case 119: return "End"
        case 120: return "F2"
        case 121: return "Page Down"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key \(code)"
        }
    }

    /// Pickable physical keys supported by `DmGamepad.m` (`kbd_gc_to_mac_vk`), grouped for touch and controller picking.
    public static var pickableKeyGroups: [(title: String, codes: [Int])] {
        [
            (ShellStrings.text("Letters"), [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]),
            (ShellStrings.text("Arrows and actions"), [126, 125, 123, 124, 49, 36, 48, 51, 53]),
            (ShellStrings.text("Numbers and symbols"), [18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24, 33, 30, 39, 43, 47, 44, 42, 50]),
            (ShellStrings.text("Function keys"), [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]),
            (ShellStrings.text("Keypad"), [82, 83, 84, 85, 86, 87, 88, 89, 91, 92, 69, 78, 67, 75, 65, 76]),
        ]
    }
}
