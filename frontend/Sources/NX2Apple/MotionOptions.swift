import Foundation
import MotionInput
import NXCore
import NXModel
import NXLauncher
import SwiftUI

extension LibraryGame {
    /// Play (including console Play) and the desktop sheet use the same fallback rows. A packed
    /// setting stays store-backed. For a missing one, send only a deliberate change at launch.
    func desktopSettings(repo: String, labels: (String) -> String, support: URL? = nil) -> [LaunchSetting]? {
        guard var list = LaunchSetting.forMac(app: appPath, titleID: titleID, repo: repo, labels: labels) else { return nil }
        if let engine = playableMacBundle?.upstream, [.nxkit, .macNativeGames, .s2arm].contains(engine) { return list }
        let inherited = motionDefaults(support: support)
        for item in MotionSetting.missing(from: Set(list.map(\.env)), mac: true) {
            var row = LaunchSetting(env: item.env, kind: item.kind, label: item.label, note: item.note, def: item.value,
                                    section: "Motion", options: item.options, min: item.minimum, max: item.maximum,
                                    step: item.step, on: item.on, off: item.off, level: "basic", needs: item.needs)
            if let value = inherited[item.env], row.accepts(value) { row.def = value }
            row.unsetValue = row.def
            list.append(row.localized(labels))
        }
        return list
    }

    /// launcher.c reads the player's file first, then the bundle. Leaving a row alone must also
    /// preserve custom mappings or gains outside the presets.
    func motionDefaults(support: URL? = nil) -> [String: String] {
        let (player, packed) = controllerEnvFiles(support: support)
        var values: [String: String] = [:]
        for file in [player, packed] {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                if (key.hasPrefix("DM_MOTION") || ["DM_PAD_PRESS_TO_JOIN", "DM_PAD_MERGE", "DM_KBD_PLAYER"].contains(key)), values[key] == nil {
                    values[key] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return values
    }
}

struct MotionSourceRow: View {
    let preview: MotionPreview
    @EnvironmentObject private var loc: Localizer
    @State private var source = MotionSource.none

    var body: some View {
        HStack {
            Text(loc.t("launch.set.motionPreview"))
            Spacer()
            Text(loc.t("launch.set.motionPreview." + source.rawValue)).foregroundStyle(DS.Color.textSecondary)
        }
        .font(DS.Font.body).padding(.horizontal, 18).padding(.vertical, 13)
        .accessibilityElement(children: .combine)
        .task(id: preview) { await preview.observe { source = $0 } }
    }
}
