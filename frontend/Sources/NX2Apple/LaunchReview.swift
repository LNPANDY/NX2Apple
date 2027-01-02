import Foundation
import NXCore
import NXModel
import NXLauncher
import AppKit

/// Everything the review and the final check must agree on. The private inputs are compared in
/// memory only. The report below deliberately has no general-purpose dictionary serialization.
struct LaunchReview: Equatable {
    let resolution: LaunchResolution
    let appPath: String
    let titleID: String
    let engine: EngineUpstreamKind
    let version: String?
    let commit: String?
    let chain: String?
    let buildID: String?
    let prewarm: PrewarmList?
    let recording: Bool
    let player: Int
    private let executableDate: Date?
    private let list: Data?
    private let saveOverride: SaveGameOverride
    private let global: SaveGlobalSettings

    @MainActor init?(selection: LaunchSelection, rows: [LaunchSetting], library: GameLibrary,
                     controls: ControlLayout?, sticks: StickDeadzoneSettings?, loc: Localizer,
                     saves: SaveSettingsStore, player: Int, recording: Bool? = nil) {
        let game = selection.game
        guard let bundle = game.playableMacBundle else { return nil }
        appPath = game.appPath
        titleID = game.titleID
        engine = bundle.upstream
        let app = URL(fileURLWithPath: game.appPath)
        let contents = app.appendingPathComponent("Contents")
        let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist"))
        let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        func safe(_ value: String?, _ pattern: String) -> String? {
            guard let value, value.count <= 48, value.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return value
        }
        version = safe(info?["DMDisplayVersion"] as? String ?? bundle.version, #"\Av?[0-9]+(\.[0-9]+){0,4}\z"#)
        commit = safe(info?["DMCommit"] as? String, #"\A[0-9a-fA-F]{7,40}(\+dirty)?\z"#)
        chain = safe(bundle.shaderChain, #"\A[0-9a-fA-F]{6,40}\z"#)
        // The ID is in the header. Never scan a multi-megabyte fixup table on a redraw.
        if let handle = try? FileHandle(forReadingFrom: contents.appendingPathComponent("Resources/dm/main.fixups.tsv")) {
            defer { try? handle.close() }
            let header = (try? handle.read(upToCount: 4096)) ?? Data()
            buildID = CheatFiles.normalizedBuildID(CheatFiles.buildID(fixups: String(decoding: header, as: UTF8.self)))
        } else { buildID = nil }
        // Code signing for macOS Game Mode can rewrite the outer nxnative launcher.
        // Track the host that will actually run this build, which signing leaves alone.
        let executable = contents.appendingPathComponent("MacOS/dmhost")
        executableDate = try? executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        list = try? Data(contentsOf: LaunchSetting.listURL(app: game.appPath))
        resolution = GameStart.resolve(selection, settings: rows, library: library, controls: controls, labels: loc.t,
                                       lang: loc.lang, sticks: sticks, screen: NSApp?.keyWindow?.screen ?? NSScreen.main,
                                       defaults: library.defaults)
        self.recording = recording ?? library.defaults.bool(forKey: FrameTimes.defaultsKey(titleID: game.titleID))
        self.player = player
        global = saves.global
        saveOverride = saves.game(game.titleID)
        // An explicit manifest or save path in an env file can redirect the runtime elsewhere.
        // Do not guess its location or read an arbitrary file for the report.
        if engine == .nxnative, resolution.files["DM_PSO_MANIFEST"] == nil, resolution.files["DM_PSO_USER"] == nil, resolution.files["DM_SAVE"] == nil {
            let save = SaveLocations.effectiveSave(titleID: game.titleID, appPath: game.appPath, global: global,
                                                  game: saveOverride, engine: DmSaveEngine())
            prewarm = PrewarmList(app: app, save: save.path)
        } else { prewarm = nil }
    }

    func identity(_ t: (String) -> String) -> String {
        let unknown = t("launch.review.unknown")
        return String(format: t("launch.review.identity"), engine.displayName, commit ?? unknown, chain ?? unknown,
                      version ?? unknown, buildID ?? unknown)
    }

    func coverage(_ recorded: PrewarmList.Recorded?, t: (String) -> String) -> String {
        let unknown = t("launch.review.unknown")
        return String(format: t("launch.review.coverage"), recorded.map { String($0.compute) } ?? unknown,
                      recorded.map { String($0.render) } ?? unknown, unknown)
    }

    func report(recorded: PrewarmList.Recorded?, outcome: PrewarmList.Outcome?, t: (String) -> String) -> String {
        var lines = ["NX2Apple \(AppUpdateStore.appVersion)", identity(t), coverage(recorded, t: t)]
        if let outcome { lines.append(outcome.detail(t)) }
        lines.append(t("launch.review.columns"))
        for key in resolution.values.keys.sorted() {
            guard let value = resolution.values[key],
                  let selected = LaunchResolution.shareable(value.selected, for: key),
                  let effective = LaunchResolution.shareable(value.effective, for: key) else { continue }
            lines.append("\(key)  \(selected) → \(effective)  (\(t(value.source.key)))")
        }
        return lines.joined(separator: "\n")
    }

    /// Migration may have materialized a personal or system default as a saved choice.
    /// Recheck both values even then, and all overrides, the screen and package identity.
    func matches(_ other: LaunchReview?) -> Bool {
        guard let other else { return false }
        return appPath == other.appPath && titleID == other.titleID && engine == other.engine &&
            version == other.version && commit == other.commit && chain == other.chain && buildID == other.buildID &&
            executableDate == other.executableDate && list == other.list && prewarm == other.prewarm &&
            player == other.player && recording == other.recording && global == other.global && saveOverride == other.saveOverride &&
            resolution.environment == other.resolution.environment && resolution.files == other.resolution.files &&
            resolution.values.mapValues(\.effective) == other.resolution.values.mapValues(\.effective) &&
            resolution.values.mapValues(\.selected) == other.resolution.values.mapValues(\.selected)
    }
}

extension PrewarmList.Outcome {
    func detail(_ t: (String) -> String) -> String {
        switch self {
        case .updated(let n): return String(format: t("launch.review.updated"), n)
        case .reused(let n): return String(format: t("launch.review.reused"), n)
        case .notFound: return t("launch.review.none")
        case .failed: return t("launch.review.failed")
        case .unavailable: return t("launch.review.unsupported")
        }
    }
}
