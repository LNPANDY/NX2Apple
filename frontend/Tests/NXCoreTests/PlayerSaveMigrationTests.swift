import XCTest
@testable import NXCore

final class PlayerSaveMigrationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PlayerSaveMigrationTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func testMigratesLegacyProfileFolderAtomicallyAndKeepsBackup() throws {
        let baseSave = root.appendingPathComponent("0100000000010000/save")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 2)
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1), ana]

        let legacy = ana.legacySaveFolder(base: baseSave)
        try FileManager.default.createDirectory(at: legacy.appendingPathComponent("slot_00"), withIntermediateDirectories: true)
        try Data("progress-v1".utf8).write(to: legacy.appendingPathComponent("slot_00/game.sav"))

        let native = AccountUsersRegistry.saveFolder(base: baseSave, slot: 2)
        let result = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profiles, active: ana)
        guard case .migrated(let fromURL, let toURL) = result else {
            return XCTFail("Expected .migrated, got \(result)")
        }
        XCTAssertEqual(fromURL.path, legacy.path)
        XCTAssertEqual(toURL.path, native.path)

        XCTAssertEqual(try String(contentsOf: native.appendingPathComponent("slot_00/game.sav")), "progress-v1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("slot_00/game.sav").path),
                      "legacy backup must never be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: PlayerSaveMigration.markerURL(for: legacy).path))

        // Running again is idempotent and returns alreadyMigrated
        let second = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profiles, active: ana)
        XCTAssertEqual(second, .alreadyMigrated)

        // Users registry was synced too
        guard case .valid(let reg) = AccountUsersRegistry.read(baseSave: baseSave) else {
            return XCTFail("Expected valid synced registry")
        }
        XCTAssertTrue(reg.contains(slot: 2))
        XCTAssertEqual(reg.nicknames[2], "Ana")
    }

    func testExistingNonEmptyNativeFolderIsNotOverwritten() throws {
        let baseSave = root.appendingPathComponent("0100000000010000/save")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 2)
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1), ana]

        let legacy = ana.legacySaveFolder(base: baseSave)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: legacy.appendingPathComponent("game.sav"))

        let native = AccountUsersRegistry.saveFolder(base: baseSave, slot: 2)
        try FileManager.default.createDirectory(at: native, withIntermediateDirectories: true)
        try Data("new-native".utf8).write(to: native.appendingPathComponent("game.sav"))

        let result = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profiles, active: ana)
        XCTAssertEqual(result, .skippedTargetNotEmpty)
        XCTAssertEqual(try String(contentsOf: native.appendingPathComponent("game.sav")), "new-native")
    }

    func testSyncUsersAndMigrateWritesV1ForEngineWithoutNicknameSupport() throws {
        let baseSave = root.appendingPathComponent("0100000000020000/save")
        let ana = PlayerProfile(id: "ana", name: "Ana", slot: 2)
        let profiles = [PlayerProfile(id: PlayerProfile.defaultID, name: "Link", slot: 1), ana]
        _ = PlayerSaveMigration.syncUsersAndMigrate(baseSave: baseSave, profiles: profiles, active: ana, supportsNicknames: false)
        let raw = try String(contentsOf: AccountUsersRegistry.registryURL(for: baseSave), encoding: .utf8)
        XCTAssertEqual(raw, "nxnative-users-1 03\n")
    }
}
