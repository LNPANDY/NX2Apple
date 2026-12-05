import XCTest
@testable import P2PKit

final class P2PKitTests: XCTestCase {
    func testAPlayerKeepsTheirKeyAndCode() throws {
        let player = P2pPlayer.generate()
        let again = try P2pPlayer.fromSecret(secret: player.secret())
        XCTAssertEqual(again.id(), player.id())
        XCTAssertEqual(again.friendCode(), player.friendCode())
        XCTAssertEqual(invitePlayer(link: player.invite()), player.id())
        XCTAssertEqual(try playerFriendCode(id: player.id()), player.friendCode())
    }
}
