import MotionInput
import Foundation

/// One row of `launcher.json` (docs/launcher.schema.json). The same fields, rules and defaults as the per-game app's
/// `Setting` in dm/ios/Sources/LauncherSettings.swift, so a value saved here means the same there.
public struct LauncherSetting: Decodable, Equatable, Sendable, Identifiable {
    public var env: String
    public var kind: String
    public var section: String?
    public var label: String
    public var note: String
    public var def: String
    public var needs: String?
    public var level: String?
    public var options: [[String]]?
    public var min: Double?
    public var max: Double?
    public var step: Double?
    public var on: String?
    public var off: String?
    public var id: String { env }
    public var sectionTitle: String { section ?? "Game" }
    public var onValue: String { on ?? "1" }
    public var offValue: String { off ?? "0" }

    enum CodingKeys: String, CodingKey { case env, kind, label, note, def = "default", section, needs, level, options, min, max, step, on, off }

    /// A range compares as numbers: a slider writes 1.00 for 1.0.
    public func isDefault(_ v: String) -> Bool {
        kind == "range" ? abs((Double(v) ?? .nan) - (Double(def) ?? .nan)) < 1e-6 : v == def
    }

    /// A saved value the game still offers.
    public func accepts(_ v: String) -> Bool {
        switch kind {
        case "choice": return options?.contains { $0.first == v } ?? false
        case "range":
            guard !v.contains(where: { $0 == "x" || $0 == "X" }), let n = Double(v), n.isFinite, let lo = min, let hi = max else { return false }
            return n >= lo && n <= hi
        case "toggle": return v == onValue || v == offValue
        default: return true
        }
    }

    /// The UserDefaults key the engine's launcher reads: `launcher.<VAR>`.
    public var defaultsKey: String { "launcher." + env }
}

/// `launcher.json`, schema 1.
public struct LauncherProfile: Decodable, Equatable, Sendable {
    public var schema: Int?
    public var game: String
    public var settings: [LauncherSetting]
    /// Routing overrides from the shared and bundled files, outside launcher.json.
    var motionRouting: [String: String] = [:]
    enum CodingKeys: String, CodingKey { case schema, game, settings }

    public static func parse(_ data: Data) throws(GameProblem) -> LauncherProfile {
        let profile: LauncherProfile
        do { profile = try JSONDecoder().decode(LauncherProfile.self, from: data) }
        catch { throw describe(error, file: "launcher.json", cause: .settingsDamaged) }
        let reason = ProblemCause.settingsDamaged.label
        if let schema = profile.schema, schema != 1 {
            throw GameProblem(cause: .settingsUnsupported, reason: hostText("Settings list not supported"), detail: hostText("launcher.json has schema \(schema), this app reads schema 1."))
        }
        guard isTitleID(profile.game) else {
            throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("game \"\(profile.game)\" in launcher.json is not 16 hex digits."))
        }
        var seen = Set<String>()
        for s in profile.settings {
            guard s.env.hasPrefix("DM_"), s.env.dropFirst(3).allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "_" }), s.env.count > 3 else {
                throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("\"\(s.env)\" is not a DM_ switch."))
            }
            guard seen.insert(s.env).inserted else {
                throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("\(s.env) appears twice in launcher.json."))
            }
            switch s.kind {
            case "choice":
                guard let o = s.options, !o.isEmpty, o.allSatisfy({ $0.count == 2 }) else {
                    throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("\(s.env) is a choice without [value, label] options."))
                }
            case "range":
                guard s.min != nil, s.max != nil, let step = s.step, step > 0 else {
                    throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("\(s.env) is a range without min, max and step."))
                }
            case "toggle": break
            default:
                throw GameProblem(cause: .settingsDamaged, reason: reason, detail: hostText("\(s.env) has the unknown kind \"\(s.kind)\"."))
            }
        }
        return profile.withShellPictureFit()
    }

    /// The shell draws Stretch itself (ShellMain.m: the game view is scaled so the engine's fitted 16:9 picture covers the
    /// screen), so it adds the choice to the engine's Picture row (Fit, Fill) when present, and supplies a Fit / Stretch
    /// Picture row itself for newer engines whose `launcher.json` no longer emits `DM_PICTURE_FIT`.
    public static let fitOption = ["fit", "Fit"]
    public static let stretchOption = ["stretch", "Stretch"]
    public static let stretchNote = "Stretch fills the screen without cropping, but the picture is stretched to the screen's shape."

    func withShellPictureFit() -> LauncherProfile {
        var copy = self
        for i in copy.settings.indices where copy.settings[i].env == "DM_PICTURE_FIT" && copy.settings[i].kind == "choice" {
            guard var options = copy.settings[i].options, !options.contains(where: { $0.first == Self.stretchOption[0] }) else { continue }
            options.append(Self.stretchOption)
            copy.settings[i].options = options
            if !copy.settings[i].note.isEmpty { copy.settings[i].note += " " }
            copy.settings[i].note += Self.stretchNote
        }
        return copy
    }

    /// Use a profile's own motion rows when present. A shared or packed env.txt can change
    /// the baseline (notably a build made with --no-motion), so On must be able to override Off.
    func withMotion(_ inherited: [String: String]) -> LauncherProfile {
        var copy = self
        copy.motionRouting = inherited.filter { ["DM_PHONE_MOTION", "DM_PAD_MERGE", "DM_PAD_PRESS_TO_JOIN"].contains($0.key) }
        for item in MotionSetting.missing(from: Set(settings.map(\.env)), mac: false) {
            var row = LauncherSetting(env: item.env, kind: item.kind, section: "Motion", label: item.label,
                                      note: item.note, def: item.value, needs: item.needs, options: item.options,
                                      min: item.minimum, max: item.maximum, step: item.step, on: item.on, off: item.off)
            if let value = inherited[item.env], row.accepts(value) { row.def = value }
            copy.settings.append(row)
        }
        return copy
    }

    /// Ensures the shell's Picture (Fit / Stretch) setting exists even when the engine's `launcher.json` omits `DM_PICTURE_FIT`.
    func withShellPictureRow() -> LauncherProfile {
        var copy = withShellPictureFit()
        if copy.settings.contains(where: { $0.env == "DM_PICTURE_FIT" }) {
            return copy
        }
        let row = LauncherSetting(
            env: "DM_PICTURE_FIT",
            kind: "choice",
            section: "Game",
            label: "Picture",
            note: Self.stretchNote,
            def: Self.fitOption[0],
            needs: nil,
            level: nil,
            options: [Self.fitOption, Self.stretchOption],
            min: nil,
            max: nil,
            step: nil,
            on: nil,
            off: nil
        )
        if let anchor = copy.settings.firstIndex(where: { $0.env == "DM_VIEWPORT_CUSTOM" || $0.env == "DM_ROTATION" }) {
            copy.settings.insert(row, at: anchor)
        } else if let lastGame = copy.settings.lastIndex(where: { $0.sectionTitle == "Game" }) {
            copy.settings.insert(row, at: lastGame + 1)
        } else {
            copy.settings.insert(row, at: 0)
        }
        return copy
    }
}
