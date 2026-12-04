import Foundation
import Testing
import ShellUI
@testable import ShellHost

@MainActor @Suite struct ShellKeyMapTests {
    @Test func keyMapSupportsAll27FunctionsRejectsModifiersAndEnforcesExclusiveKeys() {
        #expect(KeyMap.functions.count == 27)
        #expect(KeyMap.functions.contains("SL"))
        #expect(KeyMap.functions.contains("SR"))
        #expect(KeyMap.functions.contains("Shake"))

        var map = KeyMap()
        #expect(map.isDefault)
        #expect(map.envValue == nil)

        // Modifier keyCodes 54...63 must be ignored
        for mod in 54...63 {
            map.set("A", to: String(mod))
        }
        #expect(map.isDefault)
        #expect(KeyMap(["A": "56", "B": "63", "X": "40"]).entries == ["X": "40"])

        // Exclusive assignment: binding A to 40 (default for B) unbinds B
        map.set("A", to: "40")
        #expect(map.binding(for: "A") == "40")
        #expect(map.binding(for: "B") == "none")
        #expect(map.envValue == "A=40,B=none")

        // Restoring default cleans entries
        map.set("A", to: KeyMap.defaultValue(for: "A"))
        map.set("B", to: KeyMap.defaultValue(for: "B"))
        #expect(map.isDefault)
        #expect(map.envValue == nil)
    }

    @Test func mergedGlobalAndPerGameKeyMapReachesLaunchEnvironment() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("t-keymap-launch"))
        shell.setKeyFunction("A", to: "40") // B becomes none

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_KEYMAP"] == "A=40,B=none")

        // Per-game override wins over global
        model.change(Fixtures.orbit, setting: "key.X", value: "35")
        await model.playNow(Fixtures.orbit)
        let merged = try #require(launcher.launched.last?.environment["DM_KEYMAP"])
        #expect(merged.contains("A=40"))
        #expect(merged.contains("X=35"))

        // Reset per-game keyboard mapping falls back to global
        model.change(Fixtures.orbit, setting: KeyMappingRows.resetID, value: "")
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_KEYMAP"] == "A=40,B=none")
    }
}
