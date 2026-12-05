import Foundation

extension OnlineFriends {
    /// Fixture players for the design gallery and the captures: friends of the fork's own network playing, online and offline, a
    /// friend from Nextendo, a request each way, a block and two games played. It never asks anyone.
    public static func sample() -> OnlineFriends {
        let kart = OnlinePresence(status: .playing, titleID: "0400C3F00006E000", game: "Mario Kart World", detail: "Knockout Tour",
                                  room: "nx2a-online://room/0400C3F00006E000/K7P4-QX2M-9TDA")
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        func own(_ id: String, _ name: String, _ code: String, _ color: String? = nil, presence: OnlinePresence = .offline,
                 favorite: Bool = false) -> OnlinePlayer {
            OnlinePlayer(key: .p2p(id), username: name, friendCode: code, color: color, presence: presence, favorite: favorite)
        }
        return OnlineFriends(
            showing: own("sakura", "Sakura", "4821-0937-5512", "#2B3A67", presence: OnlinePresence(status: .online)),
            invite: "nx2a-online://friend/sakura",
            list: FriendList(
                friends: [
                    own("mio", "Mio", "1180-2231-9043", "#1D5E7A", presence: kart, favorite: true),
                    own("kaito", "Kaito", "7712-5530-1209", "#6B3A5C", presence: OnlinePresence(status: .online)),
                    OnlinePlayer(key: .nextendo(1004), username: "rin", friendCode: "3390-1182-4410", color: "#3F6B3A")
                ],
                requests: [own("haru", "Haru", "5521-8830-1127", "#7A5A1D")],
                sent: [own("noa", "Noa", "9031-4472-0086", "#3A4A7A")]),
            blocked: [own("spam", "spam", "0000-1111-2222")],
            played: [PlayedGame(titleID: "0400C3F00006E000", name: "Mario Kart World", seconds: 41 * 3600, lastPlayed: now),
                     PlayedGame(titleID: "0100000000010000", name: "Super Mario Odyssey", seconds: 18 * 3600, lastPlayed: now - 9 * 86_400)])
    }
}

extension P2PFriends {
    /// A player with no room (`hosting` nil), or in a room of Mario Kart World with two others, for the captures. It never asks anyone.
    public static func sample(hosting: Bool?) -> P2PFriends {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("p2p-sample-\(UUID().uuidString)")
        let friends = P2PFriends(folder: folder, defaults: UserDefaults(suiteName: "p2p-sample-\(UUID().uuidString)") ?? .standard)
        if let hosting {
            let members = hosting
                ? [RoomMember(id: "kaito", name: "Kaito", host: false, connected: true), RoomMember(id: "haru", name: "Haru", host: false, connected: false)]
                : [RoomMember(id: "mio", name: "Mio", host: true, connected: true), RoomMember(id: "kaito", name: "Kaito", host: false, connected: true)]
            friends.room = OnlineRoom(titleID: "0400C3F00006E000", code: "K7P4-QX2M-9TDA", hosting: hosting, players: 2, members: members)
        }
        return friends
    }
}
