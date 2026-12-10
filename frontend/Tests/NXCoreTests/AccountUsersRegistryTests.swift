import XCTest
@testable import NXCore

final class AccountUsersRegistryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AccountUsersRegistryTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func testNicknameValidationMatchesUpstreamRules() {
        XCTAssertTrue(AccountUsersRegistry.isValidNickname("Player 1"))
        XCTAssertTrue(AccountUsersRegistry.isValidNickname(String(repeating: "a", count: 32)))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname(String(repeating: "a", count: 33)))
        // 10 CJK chars = 30 UTF-8 bytes (valid); 11 CJK chars = 33 UTF-8 bytes (invalid)
        XCTAssertTrue(AccountUsersRegistry.isValidNickname(String(repeating: "あ", count: 10)))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname(String(repeating: "あ", count: 11)))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname(""))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname(" Ana"))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname("Ana "))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname("Ana\tBob"))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname("Ana\nBob"))
        XCTAssertFalse(AccountUsersRegistry.isValidNickname("Ana\u{007F}"))
    }

    func testSaveFolderAndCloudArchiveNamesAlignWithUpstream() {
        let base = URL(fileURLWithPath: "/Users/x/Library/Application Support/nxnative/0100000000010000/save")
        XCTAssertEqual(AccountUsersRegistry.saveFolder(base: base, slot: 1).path, base.path)
        XCTAssertEqual(AccountUsersRegistry.saveFolder(base: base, slot: 2).path, base.path + "_user2")
        XCTAssertEqual(AccountUsersRegistry.saveFolder(base: base, slot: 8).path, base.path + "_user8")

        let trailingSlash = URL(fileURLWithPath: "/Games/save/0100000000010000/")
        XCTAssertEqual(AccountUsersRegistry.saveFolder(base: trailingSlash, slot: 3).path, "/Games/save/0100000000010000_user3")

        XCTAssertEqual(AccountUsersRegistry.cloudArchiveName(slot: 1), "save.dmsync")
        XCTAssertEqual(AccountUsersRegistry.cloudArchiveName(slot: 2), "save_user2.dmsync")
        XCTAssertEqual(AccountUsersRegistry.cloudArchiveName(slot: 8), "save_user8.dmsync")
    }

    func testEncodeDecodeV1AndV2AndPreserveInGameSlots() throws {
        let save = root.appendingPathComponent("save")
        let registryURL = AccountUsersRegistry.registryURL(for: save)

        // Seed an in-game registered slot 4 (mask 0x09 = bit0 | bit3) with custom nickname in v2 format
        let initial = "nxnative-users-2 09\nname 4 InGameHero\n"
        try initial.write(to: registryURL, atomically: true, encoding: .utf8)

        guard case .valid(let parsed) = AccountUsersRegistry.read(baseSave: save) else {
            return XCTFail("Expected valid v2 registry")
        }
        XCTAssertEqual(parsed.slots, [1, 4])
        XCTAssertEqual(parsed.nicknames[4], "InGameHero")

        // Sync launcher profiles (slot 1 default + slot 2 "Ana")
        let profiles = [
            PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1),
            PlayerProfile(id: "ana", name: "Ana", slot: 2),
        ]
        XCTAssertTrue(AccountUsersRegistry.sync(baseSave: save, profiles: profiles))

        guard case .valid(let merged) = AccountUsersRegistry.read(baseSave: save) else {
            return XCTFail("Expected merged valid v2 registry")
        }
        XCTAssertEqual(merged.slots, [1, 2, 4])
        XCTAssertEqual(merged.nicknames[2], "Ana")
        XCTAssertEqual(merged.nicknames[4], "InGameHero", "in-game registered slot 4 must be preserved")

        let raw = try String(contentsOf: registryURL, encoding: .utf8)
        XCTAssertEqual(raw, "nxnative-users-2 0b\nname 2 Ana\nname 4 InGameHero\n")
    }

    func testV1WrittenWhenNoCustomNicknamesExist() throws {
        let save = root.appendingPathComponent("save-v1")
        let reg = AccountUsersRegistry.Registry(mask: 0x03, nicknames: [:])
        XCTAssertTrue(AccountUsersRegistry.writeAtomically(reg, baseSave: save))
        let raw = try String(contentsOf: AccountUsersRegistry.registryURL(for: save), encoding: .utf8)
        XCTAssertEqual(raw, "nxnative-users-1 03\n")
    }

    func testCorruptRegistryIsNotOverwritten() throws {
        let save = root.appendingPathComponent("save-corrupt")
        let registryURL = AccountUsersRegistry.registryURL(for: save)
        let garbage = "corrupt-header\n123\n"
        try garbage.write(to: registryURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(AccountUsersRegistry.read(baseSave: save), .corrupt)
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1)]
        XCTAssertFalse(AccountUsersRegistry.sync(baseSave: save, profiles: profiles))
        XCTAssertEqual(try String(contentsOf: registryURL, encoding: .utf8), garbage)
    }

    func testSyncWithoutNicknameSupportWritesV1MaskOnly() throws {
        let save = root.appendingPathComponent("save-oldengine")
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1),
                        PlayerProfile(id: "ana", name: "Ana", slot: 2)]
        XCTAssertTrue(AccountUsersRegistry.sync(baseSave: save, profiles: profiles, supportsNicknames: false))
        let raw = try String(contentsOf: AccountUsersRegistry.registryURL(for: save), encoding: .utf8)
        XCTAssertEqual(raw, "nxnative-users-1 03\n")
    }

    func testSyncWithoutNicknameSupportDowngradesExistingV2KeepingMask() throws {
        let save = root.appendingPathComponent("save-downgrade")
        let url = AccountUsersRegistry.registryURL(for: save)
        try "nxnative-users-2 07\nname 1 Link\nname 3 Zelda\n".write(to: url, atomically: true, encoding: .utf8)
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1)]
        XCTAssertTrue(AccountUsersRegistry.sync(baseSave: save, profiles: profiles, supportsNicknames: false))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "nxnative-users-1 07\n")
    }

    func testSyncWithNicknameSupportStillWritesV2() throws {
        let save = root.appendingPathComponent("save-newengine")
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1)]
        XCTAssertTrue(AccountUsersRegistry.sync(baseSave: save, profiles: profiles))
        let raw = try String(contentsOf: AccountUsersRegistry.registryURL(for: save), encoding: .utf8)
        XCTAssertEqual(raw, "nxnative-users-2 01\nname 1 Link\n")
    }

    func testEngineSupportsV2DetectsMarkerInDmhost() throws {
        func makeApp(_ name: String, binary: Data?) throws -> String {
            let app = root.appendingPathComponent(name + ".app")
            let macOS = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            if let binary { try binary.write(to: macOS.appendingPathComponent("dmhost")) }
            return app.path
        }
        let filler = Data(repeating: 0xAB, count: 4096)
        let withMarker = filler + Data("nxnative-users-2 %02x\n".utf8) + filler
        let oldOnly = filler + Data("nxnative-users-1 %x %c".utf8) + filler
        XCTAssertTrue(AccountUsersRegistry.engineSupportsV2(appPath: try makeApp("new", binary: withMarker)))
        XCTAssertFalse(AccountUsersRegistry.engineSupportsV2(appPath: try makeApp("old", binary: oldOnly)))
        XCTAssertTrue(AccountUsersRegistry.engineSupportsV2(appPath: try makeApp("none", binary: nil)),
                      "no dmhost means unchanged behaviour")
    }
}
