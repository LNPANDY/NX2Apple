import Foundation
import Testing
import ShellUI

@Suite struct ShellPlayerStoreTests {
    private func store(_ name: String) -> ShellSettingsStore {
        ShellSettingsStore(defaults: TestDefaults.make(name))
    }

    @Test func crudEnforcesEightSlotCapValidationUniquenessAndSlot1Protection() {
        let s = store("t-player-crud")
        #expect(s.players.count == 1)
        #expect(s.players[0].slot == 1 && s.players[0].isDefault)
        #expect(s.activePlayerSlot == 1)

        // Validation rules: 1..32 UTF-8 bytes, no ASCII control characters, no duplicates
        #expect(s.createPlayer(name: "   ") == nil)
        #expect(s.createPlayer(name: String(repeating: "a", count: 33)) == nil)
        #expect(s.createPlayer(name: "Bad\u{0007}Name") == nil)
        #expect(s.createPlayer(name: String(repeating: "あ", count: 11)) == nil)
        #expect(s.createPlayer(name: "Player 1") == nil)

        for slot in 2...8 {
            let p = s.createPlayer(name: "Hero \(slot)")
            #expect(p?.slot == slot)
            #expect(s.activePlayerSlot == slot)
        }
        #expect(s.isPlayersFull)
        #expect(s.createPlayer(name: "Overflow") == nil)
        #expect(s.createPlayer(name: "hero 2") == nil)

        // Slot 1 cannot be removed
        s.removePlayer(slot: 1)
        #expect(s.players.count == 8)

        // Removing active slot falls back to slot 1
        s.selectPlayer(slot: 8)
        s.removePlayer(slot: 8)
        #expect(s.activePlayerSlot == 1)
        #expect(s.players.count == 7)
        #expect(!s.isPlayersFull)

        // Rename validates uniqueness and UTF-8 bytes
        #expect(s.renamePlayer(slot: 2, to: "Zelda"))
        #expect(!s.renamePlayer(slot: 3, to: "zelda"))
        #expect(!s.renamePlayer(slot: 2, to: String(repeating: "x", count: 33)))
        #expect(s.players.first(where: { $0.slot == 2 })?.name == "Zelda")
    }

    @Test func slotHelpersAlignWithUpstreamPaths() {
        #expect(ShellPlayerValidation.saveFolderName(slot: 1) == "save")
        #expect(ShellPlayerValidation.saveFolderName(slot: 2) == "save_user2")
        #expect(ShellPlayerValidation.cloudArchiveName(slot: 1) == "save.dmsync")
        #expect(ShellPlayerValidation.cloudArchiveName(slot: 2) == "save_user2.dmsync")
    }
}
