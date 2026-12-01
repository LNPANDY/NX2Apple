import XCTest
@testable import NXCore

final class MacMenuTextTests: XCTestCase {
    func testAllTenLanguagesProduceCompleteMacMenuPayload() {
        let codes = ["en", "zh", "ja", "ko", "de", "es", "fr", "it", "pt-br", "sv"]
        let enEntries = MacMenuText.entries(for: .en)
        XCTAssertFalse(enEntries.isEmpty)
        XCTAssertEqual(enEntries["settings.menu"], "Settings")

        for code in codes {
            let lang = Lang(code)
            let env = MacMenuText.environment(lang: lang)
            XCTAssertEqual(env["DM_MAC_MENU_LANG"], code)
            guard let raw = env["DM_MAC_MENU_TEXT"],
                  let data = raw.data(using: .utf8),
                  let decoded = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else {
                XCTFail("invalid DM_MAC_MENU_TEXT JSON for \(code)")
                continue
            }
            XCTAssertEqual(Set(decoded.keys), Set(enEntries.keys), "missing keys in \(code)")
            for (k, v) in decoded {
                XCTAssertFalse(v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty value for \(code):\(k)")
                XCTAssertFalse(v.contains("\u{003B}"), "semicolon in \(code):\(k)")
                XCTAssertFalse(v.contains("\u{FF1B}"), "fullwidth semicolon in \(code):\(k)")
                XCTAssertFalse(v.contains("\u{2014}"), "em-dash in \(code):\(k)")
            }
        }
    }

    func testMissingOverlayKeyFallsBackToEnglishSafely() {
        let customCatalogs: [String: [String: String]] = [
            "en": [
                "macMenu.settings.menu": "Settings",
                "macMenu.cheats.menu": "Cheats",
                "other.key": "Ignored"
            ],
            "ja": [
                "macMenu.settings.menu": "設定",
                "macMenu.cheats.menu": "   "
            ]
        ]
        let entries = MacMenuText.entries(for: Lang("ja"), catalogs: customCatalogs)
        XCTAssertEqual(entries, [
            "settings.menu": "設定",
            "cheats.menu": "Cheats"
        ])
    }
}
