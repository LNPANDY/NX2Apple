import XCTest
@testable import NX2Apple
@testable import NXCore

/// Personal defaults reaching a game (LNPANDY/NX2Apple#680) and the language precedence of #282.
final class PersonalDefaultsApplyTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private var bundleID: String { TestPreferences.domain(in: temporary, "personal") }

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("nxnative-personal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        CFPreferencesAppSynchronize(bundleID as CFString)
        try FileManager.default.removeItem(at: temporary)
    }

    private func language(default def: String = "en-US") -> LaunchSetting {
        LaunchSetting(env: "DM_LANG", kind: "choice", label: "Game language", note: "", def: def, section: "Game",
                      options: [["en-US", "American English"], ["de", "German"], ["fr", "French"]], min: nil, max: nil, step: nil, on: nil, off: nil)
    }
    private func rumble() -> LaunchSetting {
        LaunchSetting(env: "DM_RUMBLE", kind: "toggle", label: "Game rumble", note: "", def: "1", section: "Controls",
                      options: nil, min: nil, max: nil, step: nil, on: nil, off: nil)
    }

    func testAPersonalLanguageFindsTheGamesNearestOne() {
        let store = SavedChoices(domain: bundleID)
        let wrote = store.applyPersonal(PersonalDefaults(values: ["DM_LANG": "de"]), to: [language()])
        XCTAssertEqual(wrote, ["DM_LANG"])
        XCTAssertEqual(store.raw("DM_LANG") as? String, "de")
    }

    func testAnExplicitChoiceIsNeverOverwritten() {
        let store = SavedChoices(domain: bundleID)
        store.set(language(), "fr")
        XCTAssertEqual(store.applyPersonal(PersonalDefaults(values: ["DM_LANG": "de"]), to: [language()]), [])
        XCTAssertEqual(store.raw("DM_LANG") as? String, "fr")
    }

    func testALanguageTheGameLacksIsLeftToTheMacsLanguage() {
        let store = SavedChoices(domain: bundleID)
        XCTAssertEqual(store.applyPersonal(PersonalDefaults(values: ["DM_LANG": "ko"]), to: [language()]), [])
        XCTAssertNil(store.raw("DM_LANG"))
    }

    func testOnlyLanguageDisplayAndRumbleAreAppliedAndRumbleOffIsWritten() {
        let store = SavedChoices(domain: bundleID)
        let render = LaunchSetting(env: "DM_RENDER_SCALE", kind: "range", label: "Render scale", note: "", def: "1.0", section: "Game",
                                   options: nil, min: 0.5, max: 1, step: 0.05, on: nil, off: nil)
        let wrote = store.applyPersonal(PersonalDefaults(values: ["DM_RUMBLE": "0", "DM_RENDER_SCALE": "0.5"]), to: [rumble(), render])
        XCTAssertEqual(wrote, ["DM_RUMBLE"])
        XCTAssertEqual(store.raw("DM_RUMBLE") as? String, "0")
        XCTAssertNil(store.raw("DM_RENDER_SCALE"))
    }

    func testNewGamesAreNotYetAppliedAndLoadedOnesAre() throws {
        var fresh = LibraryGame(titleID: "0100000000000001", name: "A")
        XCTAssertFalse(fresh.defaultsApplied, "a game the library adds gets the defaults before its first start")
        let data = try JSONEncoder().encode(fresh)
        fresh = try JSONDecoder().decode(LibraryGame.self, from: data)
        XCTAssertFalse(fresh.defaultsApplied)
    }

    func testPersonalLanguageAppliesToNxkitLanguageRow() {
        let nxkitLang = LaunchSetting(
            env: "NXKIT_LANGUAGE", kind: "choice", label: "Game language", note: "", def: "", section: "Game",
            options: [["", "Same as the Mac"], ["en-US", "English (US)"], ["zh-Hans", "简体中文"], ["de", "Deutsch"]],
            min: nil, max: nil, step: nil, on: nil, off: nil
        )
        let store = SavedChoices(domain: bundleID)
        XCTAssertEqual(store.applyPersonal(PersonalDefaults(values: ["DM_LANG": "zh-Hans"]), to: [nxkitLang]), ["NXKIT_LANGUAGE"])
        XCTAssertEqual(store.raw("NXKIT_LANGUAGE") as? String, "zh-Hans")
        // Explicit choice is never overwritten
        XCTAssertEqual(store.applyPersonal(PersonalDefaults(values: ["DM_LANG": "de"]), to: [nxkitLang]), [])
        XCTAssertEqual(store.raw("NXKIT_LANGUAGE") as? String, "zh-Hans")
    }

    func testPersonalLanguageWritesAppleLanguagesForMacNativeGamesWithoutOverwriting() throws {
        let app = temporary.appendingPathComponent("Odyssey [MacNativeGames].app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "DMUpstream": EngineUpstreamKind.macNativeGames.rawValue
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))

        let library = GameLibrary(file: temporary.appendingPathComponent("library-mng.json"))
        let missingApp = temporary.appendingPathComponent("Missing [MacNativeGames].app").path
        library.games = [
            LibraryGame(titleID: "0100000000010000", name: "Super Mario Odyssey", appPath: app.path),
            LibraryGame(titleID: "0100000000010001", name: "Unbuilt MNG", appPath: missingApp)
        ]

        func perAppLanguages() -> [String]? {
            CFPreferencesCopyValue("AppleLanguages" as CFString, bundleID as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]
        }
        library.applyPersonalDefaults(PersonalDefaults(values: ["DM_LANG": "zh-Hans"]))
        XCTAssertTrue(library.games[0].defaultsApplied)
        XCTAssertFalse(library.games[1].defaultsApplied, "unbuilt MacNativeGames path waits until the bundle exists")
        XCTAssertEqual(perAppLanguages(), ["zh-Hans"])
        XCTAssertEqual(CFPreferencesCopyAppValue("AppleLanguages" as CFString, bundleID as CFString) as? [String], ["zh-Hans"])

        // Existing AppleLanguages is never overwritten on a second pass
        let store = SavedChoices(domain: bundleID)
        XCTAssertFalse(store.applyPersonalAppleLanguage(PersonalDefaults(values: ["DM_LANG": "ja"])))
        XCTAssertEqual(perAppLanguages(), ["zh-Hans"])
    }
}
