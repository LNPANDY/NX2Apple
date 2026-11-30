import Foundation

/// Builds the Mac in-game menu localization environment (`DM_MAC_MENU_LANG` and `DM_MAC_MENU_TEXT`)
/// so a Mac game started from NX2Apple immediately speaks the launcher's selected language across
/// its menu bar, Settings, Cheats panel, Amiibo picker and Controller Mapping panel.
package enum MacMenuText {
    package static let prefix = "macMenu."

    /// Short-key dictionary (`settings.menu` -> localized string) for `lang`, with English fallbacks
    /// filled in for any key that an overlay catalog omits.
    package static func entries(for lang: Lang, catalogs: [String: [String: String]] = L10n.catalogs) -> [String: String] {
        let english = catalogs["en"] ?? [:]
        let target = catalogs[lang.code] ?? [:]
        var out: [String: String] = [:]
        for (fullKey, fallback) in english where fullKey.hasPrefix(prefix) {
            let shortKey = String(fullKey.dropFirst(prefix.count))
            let chosen = target[fullKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            out[shortKey] = chosen.isEmpty ? fallback : chosen
        }
        return out
    }

    /// Compact single-line UTF-8 JSON object of `entries(for:)`, or nil if no `macMenu.*` keys exist.
    package static func jsonPayload(for lang: Lang, catalogs: [String: [String: String]] = L10n.catalogs) -> String? {
        let map = entries(for: lang, catalogs: catalogs)
        guard !map.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// Environment variables passed to the Mac game process at launch.
    package static func environment(lang: Lang, catalogs: [String: [String: String]] = L10n.catalogs) -> [String: String] {
        var env: [String: String] = ["DM_MAC_MENU_LANG": lang.code]
        if let payload = jsonPayload(for: lang, catalogs: catalogs) {
            env["DM_MAC_MENU_TEXT"] = payload
        }
        return env
    }
}
