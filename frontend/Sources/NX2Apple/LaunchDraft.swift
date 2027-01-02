import Foundation
import NXCore

/// A projection of the game's choices after migration. Opening Options must not move a preference,
/// import controller maps, touch saves or start a signing job. Keep the packed default separate from
/// the Mac language the launcher would preselect, especially for DM_SAVED_CHOICES=0.
struct LaunchSelection {
    var game: LibraryGame
    var saved: [String: String] = [:]
    var sources: [String: LaunchSource] = [:]

    init(game: LibraryGame, rows: [LaunchSetting], personal: PersonalDefaults) {
        self.game = game
        let store = SavedChoices(app: game.appPath, titleID: game.titleID)
        for row in rows {
            let key = row.env
            if !row.storeBacked {
                if !game.defaultsApplied, key == "DM_FULLSCREEN", game.launchOptions[key] == nil,
                   let value = SavedChoices.personalValue(personal, for: row), value != "0" {
                    self.game.launchOptions[key] = value
                    sources[key] = .personal
                } else if game.launchOptions[key] != nil || (key == MacGameMode.optionEnv && game.macGameModeDesired) {
                    sources[key] = .saved
                }
                continue
            }
            self.game.launchOptions[key] = nil
            if let raw = store.raw(key) {
                if let value = raw as? String, row.accepts(value) {
                    saved[key] = value
                    sources[key] = .saved
                }
            } else if let legacy = game.launchOptions[key], row.accepts(legacy),
                      !(row.packedDefault.map { $0 == legacy } ?? row.isDefault(legacy)) {
                saved[key] = legacy
                sources[key] = .saved
            } else if !game.defaultsApplied, let value = SavedChoices.personalValue(personal, for: row),
                      row.env == "DM_LANG" || row.env == "NXKIT_LANGUAGE" || !row.isDefault(value) {
                saved[key] = value
                sources[key] = .personal
            } else if let code = row.macLanguage {
                saved[key] = code
                sources[key] = .system
            }
        }
    }

    func value(_ row: LaunchSetting) -> String {
        row.storeBacked ? saved[row.env] ?? row.packedDefault ?? row.def : game.launchValue(row)
    }

    mutating func set(_ row: LaunchSetting, _ value: String, source: LaunchSource) {
        let reset = row.isDefault(value)
        if row.storeBacked {
            saved[row.env] = reset && row.packedDefault == nil ? nil : value
        } else if row.env == MacGameMode.optionEnv {
            // Explicit off must win over a currently enabled Info.plist until Play applies it.
            game.launchOptions[row.env] = value
        } else {
            game.launchOptions[row.env] = reset ? nil : value
        }
        sources[row.env] = reset && source != .preset ? (row.macLanguage == nil ? nil : .system) : source
    }
}

struct LaunchDraft {
    private(set) var edits: [String: String] = [:]
    private var presets = Set<String>()
    var mods: [String]?
    var recording: Bool?
    var useForNew = false
    var pending: Bool { !edits.isEmpty || mods != nil || recording != nil || useForNew }

    mutating func set(_ row: LaunchSetting, _ value: String, from initial: LaunchSelection, preset: Bool = false) {
        guard row.accepts(value) else { return }
        let old = initial.value(row)
        let same = row.kind == "range" ? Double(old) == Double(value) : old == value
        edits[row.env] = same ? nil : value
        if preset && !same { presets.insert(row.env) } else { presets.remove(row.env) }
    }

    /// Only the combinations explicitly offered by this game. No changes to mappings, motion,
    /// calibration, audio or unrelated performance switches.
    enum Preset: String, CaseIterable {
        case handheld, docked
        var values: [String: String] {
            switch self {
            case .handheld: return ["DM_OPMODE": "0", "DM_FPS_TARGET": "30"]
            case .docked: return ["DM_OPMODE": "1", "DM_FPS_TARGET": "60"]
            }
        }
        func supported(_ rows: [LaunchSetting]) -> Bool {
            values.allSatisfy { key, value in rows.contains { $0.env == key && $0.kind == "choice" && $0.accepts(value) } }
        }
    }

    mutating func stage(_ preset: Preset, rows: [LaunchSetting], from initial: LaunchSelection) {
        guard preset.supported(rows) else { return }
        for row in rows {
            if let value = preset.values[row.env] { set(row, value, from: initial, preset: true) }
        }
    }

    mutating func restore(_ rows: [LaunchSetting], from initial: LaunchSelection) {
        for row in rows { set(row, row.def, from: initial) }
    }

    func applying(to initial: LaunchSelection, rows: [LaunchSetting]) -> LaunchSelection {
        var result = initial
        for row in rows {
            if let value = edits[row.env], row.accepts(value) {
                result.set(row, value, source: presets.contains(row.env) ? .preset : .draft)
            }
        }
        if let mods { result.game.mods = mods }
        return result
    }

    /// Update only rows still offered by the same app. Batch the game's preference keys and
    /// compensate on failure of either store. No observer sees a partially edited library game.
    @MainActor func apply(to library: GameLibrary, initial: LaunchSelection, rows: [LaunchSetting]) -> Bool {
        let game = initial.game
        guard let i = library.games.firstIndex(where: { $0.id == game.id && $0.appPath == game.appPath }),
              edits.allSatisfy({ key, value in rows.contains { $0.env == key && $0.accepts(value) } }) else { return false }
        let current = LaunchSelection(game: library.games[i], rows: rows, personal: .load(library.defaults))
        guard edits.keys.allSatisfy({ key in
            guard let row = rows.first(where: { $0.env == key }) else { return false }
            return current.value(row) == initial.value(row)
        }) else { return false }
        if mods != nil {
            guard current.game.mods == game.mods, !game.isMacNativeGamesBuild, !NxkitLaunch.isNxkit(app: game.appPath) else { return false }
        }
        let result = applying(to: current, rows: rows)
        var proposed = library.games
        proposed[i] = result.game
        if !rows.isEmpty { proposed[i].defaultsApplied = true }
        let store = SavedChoices(app: game.appPath, titleID: game.titleID)
        var old: [String: Any] = [:], updates: [String: Any] = [:], remove: [String] = []
        for row in rows where row.storeBacked {
            let raw = store.raw(row.env)
            guard edits[row.env] != nil || (raw == nil && result.saved[row.env] != nil) else { continue }
            let key = SavedChoices.key(row.env)
            old[key] = raw
            if let value = result.saved[row.env] { updates[key] = value } else { remove.append(key) }
        }
        func write(_ values: [String: Any], removing: [String]) -> Bool {
            guard !values.isEmpty || !removing.isEmpty else { return true }
            CFPreferencesSetMultiple(values as CFDictionary, removing as CFArray, store.domain as CFString,
                                     kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            return CFPreferencesAppSynchronize(store.domain as CFString)
        }
        guard write(updates, removing: remove), proposed == library.games || library.save(proposed) else {
            _ = write(old, removing: updates.keys.filter { old[$0] == nil })
            return false
        }
        if let recording { library.defaults.set(recording, forKey: FrameTimes.defaultsKey(titleID: game.titleID)) }
        if useForNew {
            var personal = PersonalDefaults.load(library.defaults)
            for row in rows where PersonalDefaults.envs.contains(row.env) {
                let value = result.value(row)
                switch row.env {
                case "DM_LANG": personal.set(value, for: row.env)
                case "DM_FULLSCREEN": personal.set(value == "1" ? "1" : "", for: row.env)
                case "DM_RUMBLE": personal.set(value == row.offValue ? "0" : "", for: row.env)
                default: break
                }
            }
            personal.save(library.defaults)
        }
        if proposed != library.games { library.games = proposed }
        return true
    }
}
