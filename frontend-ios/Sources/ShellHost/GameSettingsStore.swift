import Foundation
#if canImport(Metal)
import Metal
#endif
#if canImport(UIKit)
import UIKit
#endif
import ShellUI

/// Per-game defaults, one suite per title ID. A suite keeps two games' choices apart without prefixes, and the keys
/// inside are the ones the per-game app uses in its standard defaults: `launcher.<VAR>`, `pickedDataBookmark`,
/// `cloudSavesBookmark`, so the engine can read the same names later.
public enum GameDefaults {
    public static let padMapKey = "padMap"
    public static let keyMapKey = "keyMap"
    public static let suitePrefix = "dev.nx2apple.shell.game."
    /// True when the player turned cloud saves off for this game. It wins over the shell's cloud-saves folder, and
    /// choosing a folder for the game clears it.
    public static let cloudSavesOffKey = "cloudSavesOff"
    public static func suite(for titleID: String) -> UserDefaults {
        UserDefaults(suiteName: suitePrefix + titleID) ?? .standard
    }
}

/// A game's saved choices over its `launcher.json`. As in dm/ios/Sources/LauncherSettings.swift, only a choice that
/// differs from the tested default is stored (a setting left alone follows a later build's defaults), a saved value
/// the game no longer offers reads as the default, and reset forgets every saved choice. A setting the player left alone
/// takes the shell's default for its variable (`shell`) when the game offers that value: game > shell > built-in.
public struct GameSettingsStore {
    public let profile: LauncherProfile
    private let defaults: UserDefaults
    private let shell: [String: String]
    private let envFile: [String: String]

    public init(profile: LauncherProfile, defaults: UserDefaults, shell: [String: String] = [:], envFile: [String: String] = [:]) {
        self.profile = profile
        self.defaults = defaults
        self.shell = shell
        self.envFile = envFile
    }

    /// The saved value as a string, as launcher.c reads it (not `string(forKey:)`, which turns a number into one).
    private func saved(_ setting: LauncherSetting) -> String? {
        (defaults.object(forKey: setting.defaultsKey) as? String).flatMap { setting.accepts($0) ? $0 : nil }
    }

    /// Accepted override from per-game `Documents/games/<title ID>/env.txt`.
    private func envFileValue(_ setting: LauncherSetting) -> String? {
        envFile[setting.env].flatMap { setting.accepts($0) ? $0 : nil }
    }

    /// What the game does without a saved choice or per-game `env.txt` override: the shell's default when offered, else built-in.
    private func fallback(_ setting: LauncherSetting) -> String {
        shell[setting.env].flatMap { setting.accepts($0) ? $0 : nil } ?? setting.def
    }

    public func hasExplicitChoice(_ setting: LauncherSetting) -> Bool { saved(setting) != nil }

    public func savedValue(for env: String) -> String? {
        guard let setting = profile.settings.first(where: { $0.env == env }) else { return nil }
        return saved(setting)
    }

    public func isFromEnvFile(_ setting: LauncherSetting) -> Bool {
        saved(setting) == nil && envFileValue(setting) != nil
    }

    public func value(of setting: LauncherSetting) -> String { saved(setting) ?? envFileValue(setting) ?? fallback(setting) }

    /// True when the row shows the shell's choice: neither explicit UI nor per-game `env.txt` sets it and the shell offers a valid value.
    public func isFromShell(_ setting: LauncherSetting) -> Bool {
        saved(setting) == nil && envFileValue(setting) == nil && shell[setting.env].map(setting.accepts) == true
    }

    /// True when the row only reflects the profile's untouched built-in default (no explicit UI choice, no per-game `env.txt`, no shell default).
    public func isBuiltInDefault(_ setting: LauncherSetting) -> Bool {
        saved(setting) == nil && envFileValue(setting) == nil && !isFromShell(setting)
    }

    public func values() -> [String: String] {
        Dictionary(profile.settings.map { ($0.env, value(of: $0)) }, uniquingKeysWith: { _, new in new })
    }

    /// Match EngineLaunchPlan for routing switches that have no row of their own.
    var motionPreviewValues: [String: String] {
        var result = profile.motionRouting.merging(shell) { _, value in value }
        result.merge(envFile) { _, value in value }
        for setting in profile.settings where result[setting.env] == nil || hasExplicitChoice(setting) {
            result[setting.env] = value(of: setting)
        }
        return result
    }

    /// Saves a choice. False when the game has no such setting or does not offer the value. A choice equal to what the
    /// game does anyway is forgotten, so it follows a later default. The game's own default is still saved when the shell
    /// asks for something else, or the shell's value would win again.
    @discardableResult public func set(_ env: String, to value: String) -> Bool {
        guard let setting = profile.settings.first(where: { $0.env == env }), setting.accepts(value) else { return false }
        let follows = shell[setting.env].flatMap { setting.accepts($0) ? $0 : nil }.map { $0 == value } ?? setting.isDefault(value)
        if follows { defaults.removeObject(forKey: setting.defaultsKey) } else { defaults.set(value, forKey: setting.defaultsKey) }
        return true
    }

    /// Back to the profile's tested defaults.
    public func reset() {
        for setting in profile.settings { defaults.removeObject(forKey: setting.defaultsKey) }
    }

    /// Any saved choice or active per-game `env.txt` override can be reset.
    public var hasModifiedSettings: Bool {
        profile.settings.contains { setting in
            saved(setting) != nil || envFileValue(setting) != nil
        }
    }
}

/// What the device can do, for the rows that only mean something on some devices (#544). `current` asks the GPU; tests pass their own.
public struct DeviceCapabilities: Equatable, Sendable {
    /// Whether the GPU samples block-compressed (BC) textures itself. Without it the engine decodes them on the CPU (profile `tex_bc_cpu`).
    public var supportsBCTextureCompression: Bool
    /// Maximum display refresh rate in Hz (e.g. 60 on standard displays, 120 on ProMotion).
    public var maxDisplayFPS: Int

    public init(supportsBCTextureCompression: Bool, maxDisplayFPS: Int = 120) {
        self.supportsBCTextureCompression = supportsBCTextureCompression
        self.maxDisplayFPS = maxDisplayFPS
    }

    private static func currentMaxDisplayFPS() -> Int {
        #if os(iOS)
        guard Thread.isMainThread else { return 120 }
        return MainActor.assumeIsolated {
            let maxFPS = UIApplication.shared.connectedScenes
                .compactMap { scene -> Int? in
                    guard let windowScene = scene as? UIWindowScene,
                          windowScene.session.role == .windowApplication else { return nil }
                    let fps = windowScene.screen.maximumFramesPerSecond
                    return fps > 0 ? fps : nil
                }
                .max()
            guard let fps = maxFPS else { return 120 }
            if ProcessInfo.processInfo.isLowPowerModeEnabled && fps > 60 {
                return 60
            }
            return fps
        }
        #else
        return 120
        #endif
    }

    #if canImport(Metal)
    public static var current: DeviceCapabilities {
        DeviceCapabilities(
            supportsBCTextureCompression: MTLCreateSystemDefaultDevice()?.supportsBCTextureCompression ?? true,
            maxDisplayFPS: currentMaxDisplayFPS()
        )
    }
    #else
    public static var current: DeviceCapabilities {
        DeviceCapabilities(supportsBCTextureCompression: true, maxDisplayFPS: currentMaxDisplayFPS())
    }
    #endif

    /// The rows that mean nothing on this device: the HDR texture downsample only changes the CPU BC decode.
    public func hides(_ env: String) -> Bool {
        env == "DM_BC6H_RGB9E5" && supportsBCTextureCompression
    }
}

/// The profile and its values as the views' sections.
public enum SettingsPresenter {
    /// A row with `needs` (`<VAR>=<value>`) is drawn only while the row that sets that variable has that value. A row
    /// naming a variable the list does not have stays drawn. Sections come in the list's order.
    public static func sections(profile: LauncherProfile, values: [String: String], fromShell: Set<String> = [],
                                fromEnvFile: Set<String> = [],
                                capabilities: DeviceCapabilities = .current) -> [SettingSection] {
        func visible(_ s: LauncherSetting) -> Bool {
            if capabilities.hides(s.env) { return false }
            guard let needs = s.needs, let eq = needs.firstIndex(of: "=") else { return true }
            guard let v = values[String(needs[..<eq])] else { return true }
            return v == String(needs[needs.index(after: eq)...])
        }
        var titles: [String] = []
        for s in profile.settings where !titles.contains(s.sectionTitle) { titles.append(s.sectionTitle) }
        return titles.compactMap { title in
            let rows = profile.settings.filter { $0.sectionTitle == title && visible($0) }.map {
                row($0, value: values[$0.env] ?? $0.def, fromShell: fromShell.contains($0.env), fromEnvFile: fromEnvFile.contains($0.env), capabilities: capabilities)
            }
            return rows.isEmpty ? nil : SettingSection(id: title, title: title, rows: rows)
        }
    }

    static func offeredOptions(for s: LauncherSetting, current value: String, capabilities: DeviceCapabilities) -> [SettingOption] {
        let options = (s.options ?? []).map { SettingOption($0[0], $0[1]) }
        guard s.env == "DM_FPS_TARGET", capabilities.maxDisplayFPS < 120 else {
            return options
        }
        return options.filter { option in
            (option.id != "120" && option.id != "40") || option.id == value
        }
    }

    static func row(_ s: LauncherSetting, value: String, fromShell: Bool = false, fromEnvFile: Bool = false,
                    capabilities: DeviceCapabilities = .current) -> SettingRow {
        let kind: SettingKind
        switch s.kind {
        case "toggle": kind = .toggle(on: s.onValue, off: s.offValue)
        case "range": kind = .range(min: s.min ?? 0, max: s.max ?? 1, step: s.step ?? 0.1, unit: s.env.hasSuffix("SCALE") ? "×" : "")
        default: kind = .choice(offeredOptions(for: s, current: value, capabilities: capabilities))
        }
        var row = SettingRow(id: s.env, label: s.label, note: s.note, kind: kind, value: value, fromShell: fromShell, fromEnvFile: fromEnvFile)
        row.changed = !fromShell && !fromEnvFile && !s.isDefault(value)   // shell defaults and env.txt overrides show their own source mark instead
        return row
    }
}
