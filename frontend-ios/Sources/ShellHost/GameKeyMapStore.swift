import Foundation
import ShellUI

/// Sparse per-game physical keyboard overrides in the game's own suite (`GameDefaults.keyMapKey`).
/// Absent entries follow the shell's global `KeyMap`; explicit entries override it (including `"none"` or default keyCode).
public struct GameKeyMapStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var entries: [String: String] {
        KeyMap.validated(defaults.dictionary(forKey: GameDefaults.keyMapKey) as? [String: String] ?? [:])
    }

    public func change(_ setting: String, value: String) {
        if setting == KeyMappingRows.resetID {
            reset()
            return
        }
        guard setting.hasPrefix("key.") else { return }
        let fn = String(setting.dropFirst(4))
        guard KeyMap.functions.contains(fn) else { return }
        var map = entries
        if value == KeyMappingRows.follow {
            map.removeValue(forKey: fn)
        } else if let norm = KeyMap.normalizedTarget(value) {
            if norm != "none" {
                for other in KeyMap.functions where other != fn && map[other] == norm {
                    map[other] = "none"
                }
            }
            map[fn] = norm
        } else {
            return
        }
        if map.isEmpty {
            reset()
        } else {
            defaults.set(map, forKey: GameDefaults.keyMapKey)
        }
    }

    public func reset() {
        defaults.removeObject(forKey: GameDefaults.keyMapKey)
    }

    public func section() -> SettingSection {
        let rows = KeyMap.functions.map { fn in
            SettingRow(
                id: "key.\(fn)",
                label: KeyMap.functionLabel(fn),
                kind: .choice([]),
                value: entries[fn] ?? KeyMappingRows.follow,
                fromShell: entries[fn] == nil
            )
        }
        return SettingSection(id: KeyMappingRows.sectionID, title: hostText("Keyboard"), rows: rows)
    }
}
