import Foundation
import Testing
import ShellUI
@testable import ShellHost

@MainActor @Suite struct ShellAccountUsersTests {
    @Test func registryEncodesDecodesPreservesInGameSlotsAndRejectsCorruptFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shell-users-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let save = dir.appendingPathComponent("save")
        let regURL = ShellAccountUsersRegistry.registryURL(for: save)

        // Seed an in-game registered slot 5 (mask 0x11 = bit0 | bit4) with nickname
        let initial = "nxnative-users-2 11\nname 5 GuestHero\n"
        try initial.write(to: regURL, atomically: true, encoding: .utf8)

        let profiles = [
            ShellPlayerProfile(id: ShellPlayerProfile.defaultID, slot: 1, name: ""),
            ShellPlayerProfile(id: "ana", slot: 2, name: "Ana"),
        ]
        #expect(ShellAccountUsersRegistry.sync(saveURL: save, profiles: profiles))

        guard case .valid(let merged) = ShellAccountUsersRegistry.read(saveURL: save) else {
            Issue.record("Expected valid merged registry")
            return
        }
        #expect((merged.mask & 0x13) == 0x13)
        #expect(merged.nicknames[2] == "Ana")
        #expect(merged.nicknames[5] == "GuestHero", "in-game registered slot 5 must stay intact")

        // Corrupt file must never be overwritten
        let bad = "not-a-valid-header\n"
        try bad.write(to: regURL, atomically: true, encoding: .utf8)
        #expect(ShellAccountUsersRegistry.read(saveURL: save) == .corrupt)
        #expect(!ShellAccountUsersRegistry.sync(saveURL: save, profiles: profiles))
        #expect(try String(contentsOf: regURL, encoding: .utf8) == bad)
    }

    @Test func hostLaunchInjectsDmUserSyncsUsersRegistryAndRespectsEnvTxt() async throws {
        let box = try Sandbox()
        try box.giveAppData()
        let shell = ShellSettingsStore(defaults: TestDefaults.make("t-users-launch"))
        let created = try #require(shell.createPlayer(name: "Ana"))
        #expect(created.slot == 2)

        let launcher = RecordingLauncher()
        let model = ShellHostModel(config: box.config(), launcher: launcher, shellSettings: shell)
        await model.playNow(Fixtures.orbit)

        let env = try #require(launcher.launched.last?.environment)
        #expect(env["DM_USER"] == "2")

        let save = box.appData.appendingPathComponent("\(Fixtures.orbit)/save")
        guard case .valid(let reg) = ShellAccountUsersRegistry.read(saveURL: save) else {
            Issue.record("Expected save.users synced on launch")
            return
        }
        #expect((reg.mask & 0x03) == 0x03)
        #expect(reg.nicknames[2] == "Ana")

        // env.txt DM_USER must win over shell active player, while an empty DM_USER= falls back to active player
        let envTxt = box.appData.appendingPathComponent("\(Fixtures.orbit)/env.txt")
        try "DM_USER=4\n".write(to: envTxt, atomically: true, encoding: .utf8)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_USER"] == nil, "env.txt DM_USER takes precedence")

        try "DM_USER=\n".write(to: envTxt, atomically: true, encoding: .utf8)
        await model.playNow(Fixtures.orbit)
        #expect(launcher.launched.last?.environment["DM_USER"] == "2", "empty DM_USER= must fall back to active shell slot")

        // Switching back to slot 1 explicitly emits DM_USER=1 (preventing stale UserDefaults fallback)
        // and still sends DM_NICK when renamed and env.txt does not override.
        try? FileManager.default.removeItem(at: envTxt)
        shell.selectPlayer(slot: 1)
        #expect(shell.renamePlayer(slot: 1, to: "Link"))
        model.refresh(Fixtures.orbit)
        await model.playNow(Fixtures.orbit)
        let env1 = try #require(launcher.launched.last?.environment)
        #expect(env1["DM_USER"] == "1")
        #expect(env1["DM_NICK"] == "Link")
    }
}
