import XCTest
@testable import NextendoKit

final class OnlineRoomTests: XCTestCase {
    func testALinkCarriesTheGameAndTheCode() {
        let code = OnlineRoom.makeCode()
        XCTAssertEqual(code.count, 14)
        XCTAssertEqual(code.split(separator: "-").count, 3)
        let room = OnlineRoom(titleID: "0100A3D008C5C000", code: code, hosting: true, players: 0)
        let read = OnlineRoom.read("  \(room.link)\n")
        XCTAssertEqual(read?.titleID, "0100A3D008C5C000")
        XCTAssertEqual(read?.code, code)
    }

    func testACodeReadsLooselyWhenTheGameIsKnown() {
        XCTAssertEqual(OnlineRoom.read("k7p4 qx2m 9tda", titleID: "0100a3d008c5c000")?.code, "K7P4-QX2M-9TDA")
        XCTAssertNil(OnlineRoom.read("k7p4 qx2m 9tda"), "a bare code needs the game")
        XCTAssertNil(OnlineRoom.read("nx2a-online://room/notatitle/K7P4-QX2M-9TDA"))
        XCTAssertNil(OnlineRoom.read("nx2a-online://friend/abc"))
    }

    @MainActor
    func testNoRoomGivesTheGameNothingExtra() {
        XCTAssertNil(P2PFriends(folder: FileManager.default.temporaryDirectory).roomEnvironment(titleID: "0100A3D008C5C000"))
    }

    @MainActor
    func testForgettingDeletesTheKeyTheFriendsAndTheName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "forget-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = MemoryStore("a key")
        let friends = P2PFriends(folder: folder, secrets: secrets, defaults: defaults)
        friends.name = "Mio"
        let list = folder.appendingPathComponent("p2p-friends.json")
        try Data("{}".utf8).write(to: list)
        await friends.forget()
        XCTAssertNil(secrets.token)
        XCTAssertFalse(FileManager.default.fileExists(atPath: list.path))
        XCTAssertTrue(friends.needsName)
        XCTAssertNil(friends.me)
        XCTAssertEqual(friends.invite, "")
    }
}
