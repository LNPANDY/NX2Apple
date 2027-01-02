import XCTest
@testable import NXCore

final class PlayerProfileTests: XCTestCase {
    func testSlugFoldsAndStaysUnique() {
        XCTAssertEqual(PlayerProfile.slug(for: "Marko Banušić", taken: []), "marko-banusic")
        XCTAssertEqual(PlayerProfile.slug(for: "Ana", taken: ["ana", "ana-2"]), "ana-3")
        XCTAssertEqual(PlayerProfile.slug(for: "玩家", taken: []), "player")
        XCTAssertEqual(PlayerProfile.slug(for: "Default", taken: []), "player")
    }

    func testDefaultPlayerEmitsSlotOneAndAddsNickWhenRenamed() {
        let base = URL(fileURLWithPath: "/Users/x/Library/Application Support/nxnative/0100000000010000/save")
        let player = PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1)
        XCTAssertEqual(player.saveFolder(base: base), base)
        XCTAssertEqual(player.environment(base: base), ["DM_USER": "1"])

        let renamed = PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1)
        XCTAssertEqual(renamed.saveFolder(base: base), base)
        XCTAssertEqual(renamed.environment(base: base), ["DM_USER": "1", "DM_NICK": "Link"])
    }

    func testDmOtherPlayerUsesNativeSlotAndKeepsCloudSyncEnabled() {
        let base = URL(fileURLWithPath: "/Users/x/Library/Application Support/nxnative/0100000000010000/save")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 2)
        XCTAssertEqual(ana.saveFolder(base: base).path, base.path + "_user2")
        let env = ana.environment(base: base)
        XCTAssertEqual(env["DM_USER"], "2")
        XCTAssertNil(env["DM_SAVE"], "native multi-user keeps the root DM_SAVE path")
        XCTAssertNil(env["DM_SAVE_SYNC"], "native multi-user allows independent cloud sync")
        XCTAssertNil(env["DM_PSO_USER"])
    }

    func testNxkitOtherPlayerPreservesLegacyProfileIsolation() {
        let base = URL(fileURLWithPath: "/Users/x/Library/Application Support/nxkit/0100000000010000/save")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 2)
        let nxkit = NxkitSaveEngine()
        XCTAssertEqual(ana.saveFolder(base: base, engine: nxkit).path,
                       "/Users/x/Library/Application Support/nxkit/0100000000010000/profiles/ana/save")
        let env = ana.environment(base: base, engine: nxkit)
        XCTAssertEqual(env["NXKIT_SAVE"], "/Users/x/Library/Application Support/nxkit/0100000000010000/profiles/ana/save")
        XCTAssertEqual(env["NXKIT_SAVE_SYNC"], "0")
    }

    func testLibraryFolderSave() {
        let base = URL(fileURLWithPath: "/Games/save/0100000000010000")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 3)
        XCTAssertEqual(ana.saveFolder(base: base).path, "/Games/save/0100000000010000_user3")
        XCTAssertEqual(ana.legacySaveFolder(base: base).path, "/Games/save/profiles/ana/0100000000010000")
    }

    func testExistingExplicitDmUserWinsAndEmptyOverrideFallsBackToProfileSlot() {
        let env = PlayerProfile(id: "ana", name: "Ana", slot: 2).environment(
            base: URL(fileURLWithPath: "/s/save"),
            existing: ["DM_USER": "5"]
        )
        XCTAssertNil(env["DM_USER"])

        let emptyOverride = PlayerProfile(id: "ana", name: "Ana", slot: 2).environment(
            base: URL(fileURLWithPath: "/s/save"),
            existing: ["DM_USER": "   "]
        )
        XCTAssertEqual(emptyOverride["DM_USER"], "2")

        let defaultEmpty = PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1).environment(
            base: URL(fileURLWithPath: "/s/save"),
            existing: ["DM_USER": ""]
        )
        XCTAssertEqual(defaultEmpty["DM_USER"], "1")
    }
}
