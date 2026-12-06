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

    func testSlotsGiveEveryMemberTheSameAddresses() {
        XCTAssertEqual(VlanAddress.text(VlanAddress.of(slot: 0)), "10.13.0.1")
        XCTAssertEqual(VlanAddress.text(VlanAddress.of(slot: 300)), "10.13.1.45")
        XCTAssertEqual(VlanAddress.slot(of: VlanAddress.of(slot: 7)), 7)
        XCTAssertNil(VlanAddress.slot(of: 0x0A0D_FFFF), "the broadcast address is no one")
        XCTAssertNil(VlanAddress.slot(of: 0x0A0E_0001), "outside the virtual LAN")
        XCTAssertTrue(VlanAddress.isBroadcast(0xFFFF_FFFF))
    }

    func testTheEngineHeaderReadsBack() throws {
        let bytes = VlanHeader.make(VlanHeader.connect, address: VlanAddress.of(slot: 2), port: 11452, localPort: 50000)
        XCTAssertEqual(bytes.count, VlanHeader.size)
        let read = try XCTUnwrap(VlanHeader.read(bytes + [1, 2, 3]))
        XCTAssertEqual(read.kind, VlanHeader.connect)
        XCTAssertEqual(read.address, VlanAddress.of(slot: 2))
        XCTAssertEqual(read.port, 11452)
        XCTAssertEqual(read.localPort, 50000)
        XCTAssertNil(VlanHeader.read(Array(bytes.prefix(11))))
        XCTAssertNil(VlanHeader.read([0x4E, 0x58] + Array(bytes.dropFirst(2))))
    }

    func testAFrameNamesBothPorts() throws {
        let frame = try XCTUnwrap(VlanFrame.read(VlanFrame.make(toPort: 11452, fromPort: 61000) + [9]))
        XCTAssertEqual(frame.toPort, 11452)
        XCTAssertEqual(frame.fromPort, 61000)
    }

    func testAvatarsComeFromTheKey() {
        XCTAssertEqual(AvatarAnimals.color(forKey: "abc"), AvatarAnimals.color(forKey: "abc"))
        XCTAssertNotEqual(AvatarAnimals.color(forKey: "abc"), AvatarAnimals.color(forKey: "abd"))
        XCTAssertEqual(AvatarAnimals.animal(inName: "Sunny Otter"), "Otter")
        XCTAssertNil(AvatarAnimals.animal(inName: "Mio"))
        XCTAssertNotNil(AvatarAnimals.emoji(AvatarAnimals.animal(forKey: "anyone")))
    }
}
