import Foundation
import NXCore

enum LaunchSource: String {
    case profile, system, personal, saved, draft, preset, launcher, console, playerFile, appFile, disabled
    var key: String { "launch.source." + rawValue }
}

extension LaunchSelection {
    func hasKeyboardChoice(in rows: [LaunchSetting]) -> Bool {
        if let choice = saved["DM_KBD_PLAYER"] { return choice != KeyboardPlayerMode.shared.rawValue }
        if rows.contains(where: { $0.storeBacked && $0.env == "DM_KBD_PLAYER" }) { return false }
        return GameStart.hasExplicitKeyboardPlayerChoice(store: SavedChoices(app: game.appPath, titleID: game.titleID), game: game)
    }
}

/// The actual environment passed by Play, plus the values the packaged launcher resolves itself.
/// File and launch overrides never round-trip through the preferences store.
struct LaunchResolution: Equatable {
    struct Value: Equatable {
        var selected: String
        var effective: String
        var source: LaunchSource
    }
    let environment: [String: String]
    var values: [String: Value] = [:]
    var files: [String: String] = [:]

    init(_ selection: LaunchSelection, rows: [LaunchSetting], environment: [String: String],
         fullscreen: Bool, nxkit: Bool, support: URL?) {
        self.environment = environment
        let game = selection.game
        var origin: [String: LaunchSource] = [:]
        if !nxkit {
            let urls = game.controllerEnvFiles(support: support)
            let keys = Set(rows.map(\.env)).union(["DM_SAVED_CHOICES", "DM_PSO_USER", "DM_PSO_MANIFEST",
                                                   "DM_SAVE", "DM_WINDOW_TOP", "DM_PAD_MERGE", "DM_KBD_PLAYER"])
            for (url, source) in [(urls.player, LaunchSource.playerFile), (urls.app, .appFile)] {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for (key, value) in Self.parse(text) where keys.contains(key) && files[key] == nil {
                    files[key] = value
                    origin[key] = source
                }
            }
        }
        let ignore = !nxkit && (environment["DM_SAVED_CHOICES"] ?? files["DM_SAVED_CHOICES"]) == "0"
        let readsStore = SavedChoices.appReadsStore(app: game.appPath)
        for row in rows {
            let key = row.env, selected = selection.value(row)
            let source = selection.sources[key] ?? (row.storeBacked ? .profile : .launcher)
            var v = Value(selected: selected, effective: selected, source: source)
            if let value = environment[key] {
                v.effective = value
                if fullscreen && ["NXKIT_FULLSCREEN", "DM_FULLSCREEN"].contains(key) { v.source = .console }
                else if row.storeBacked && (readsStore || value != selection.saved[key]) { v.source = .launcher }
            } else if let value = files[key], key != MacGameMode.optionEnv {
                v.effective = value
                v.source = origin[key] ?? .appFile
            } else if row.storeBacked && ignore && readsStore {
                v.effective = row.packedDefault ?? row.def
                v.source = .disabled
            }
            values[key] = v
        }
        // front_mac.m ignores fullscreen for the all-Spaces floating window.
        if files["DM_WINDOW_TOP"] == "spaces", environment["DM_WINDOW_TOP"] == nil {
            values["DM_FULLSCREEN"]?.effective = "0"
            values["DM_FULLSCREEN"]?.source = origin["DM_WINDOW_TOP"] ?? .appFile
        }
    }

    /// launcher.c's env_file: first definition wins. Leading space *after* '=' is part of the value.
    static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if !key.isEmpty, result[key] == nil { result[key] = String(trimmed[trimmed.index(after: eq)...]) }
        }
        return result
    }

    /// Never copy raw JSON labels, custom options, environment dictionaries, display identifiers,
    /// controller maps or file names. Even an allowlisted variable can contain arbitrary file text.
    static func shareable(_ value: String, for key: String) -> String? {
        switch key {
        case "DM_FULLSCREEN", "NXKIT_FULLSCREEN", "DM_FRAMEGEN", "DM_DYNAMIC_RESOLUTION", "DM_OPMODE",
             "DM_WINDOW_TOP", "DM_METAL_HUD", "NXKIT_METAL_HUD", "DM_PSO_MTL4", "DM_PSO_PREBUILD",
             "DM_AUDIO_MUTE", "DM_RUMBLE", "NXKIT_RUMBLE", "MAC_GAME_MODE", "DM_NVN_ENC_THREAD":
            return ["", "0", "1"].contains(value) ? (value.isEmpty ? "0" : value) : nil
        case "DM_FPS_TARGET", "DM_PSO_WARM_MAX", "DM_NVN_ANISO", "DM_HDR", "DM_DISPLAY_RES":
            if key == "DM_DISPLAY_RES", value == "auto" { return value }
            guard value.count <= 6, let n = UInt(value) else { return nil }
            return String(n)
        case "DM_RENDER_SCALE":
            guard let n = Double(value), (0...10).contains(n) else { return nil }
            return String(format: "%.2f", n)
        case "DM_UPSCALER", "DM_PRESENT_UPSCALE": return ["game", "off", "metalfx"].contains(value) ? value : nil
        case "NXKIT_OP_MODE": return ["docked", "handheld"].contains(value) ? value : nil
        default: return nil
        }
    }
}
