import XCTest
import NXCore
@testable import NXModel

@MainActor final class PlayerProfileStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        (suite, defaults) = TestDefaults.suite("PlayerProfileStoreTests")
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testStartsWithTheDefaultPlayer() {
        let store = PlayerProfileStore(defaults: defaults)
        XCTAssertEqual(store.profiles.map(\.id), [PlayerProfile.defaultID])
        XCTAssertTrue(store.active.isDefault)
        XCTAssertEqual(store.displayName(store.active), "Player 1")
    }

    func testCreateSelectsAndPersists() {
        let store = PlayerProfileStore(defaults: defaults)
        XCTAssertNotNil(store.create(name: "  Ana "))
        XCTAssertEqual(store.active.name, "Ana")
        XCTAssertNil(store.create(name: "ana"), "names are unique, ignoring case")
        XCTAssertNil(store.create(name: "   "))
        let again = PlayerProfileStore(defaults: defaults)
        XCTAssertEqual(again.profiles.count, 2)
        XCTAssertEqual(again.active.id, "ana")
    }

    func testRenameKeepsTheFolder() {
        let store = PlayerProfileStore(defaults: defaults)
        store.create(name: "Ana")
        store.rename("ana", to: "Anna")
        XCTAssertEqual(store.active.id, "ana")
        XCTAssertEqual(store.active.name, "Anna")
    }

    func testRemoveFallsBackToDefaultAndKeepsDefault() {
        let store = PlayerProfileStore(defaults: defaults)
        store.create(name: "Ana")
        store.remove(PlayerProfile.defaultID)
        XCTAssertEqual(store.profiles.count, 2)
        store.remove("ana")
        XCTAssertTrue(store.active.isDefault)
        XCTAssertEqual(store.profiles.count, 1)
    }

    func testCapsAtEightPlayersAndRejectsInvalidNicknames() {
        let store = PlayerProfileStore(defaults: defaults)
        for i in 2...8 {
            let p = store.create(name: "P\(i)")
            XCTAssertEqual(p?.slot, i)
        }
        XCTAssertTrue(store.isFull)
        XCTAssertNil(store.create(name: "P9"))
        store.remove("p3")
        XCTAssertFalse(store.isFull)
        let reused = store.create(name: "Reused")
        XCTAssertEqual(reused?.slot, 3)

        XCTAssertFalse(store.canUse(name: String(repeating: "a", count: 33)))
        XCTAssertFalse(store.canUse(name: "Bad\u{0007}Name"))
        XCTAssertTrue(store.canUse(name: String(repeating: "あ", count: 10)))
        XCTAssertFalse(store.canUse(name: String(repeating: "あ", count: 11)))
    }

    func testLegacyPlayersJSONUpgradesWithStableSlots() throws {
        let legacyJSON = #"[{"id":"default","name":""},{"id":"ana","name":"Ana"},{"id":"bob","name":"Bob"}]"#
        defaults.set(Data(legacyJSON.utf8), forKey: "players.list")
        let store = PlayerProfileStore(defaults: defaults)
        XCTAssertEqual(store.profiles.map(\.effectiveSlot), [1, 2, 3])
        let reloaded = PlayerProfileStore(defaults: defaults)
        XCTAssertEqual(reloaded.profiles.map(\.slot), [1, 2, 3])
    }
}
