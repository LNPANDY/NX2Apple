import Foundation

extension NextendoFriends {
    /// Fixture players for the design gallery and the captures: a profile, friends playing, online and offline, a request each
    /// way, a block and two games played. It never asks Nextendo.
    public static func sample() -> NextendoFriends {
        let kart = OnlinePresence(status: .playing, titleID: "0400C3F00006E000", game: "Mario Kart World", detail: "Knockout Tour")
        let day: TimeInterval = 86_400
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        return NextendoFriends(
            showing: OnlinePlayer(key: .nextendo(1001), username: "sakura", name: "Sakura", friendCode: "4821-0937-5512", color: "#2B3A67",
                                    presence: OnlinePresence(status: .online)),
            list: FriendList(
                friends: [
                    OnlinePlayer(key: .nextendo(1002), username: "mio", name: "Mio", friendCode: "1180-2231-9043", color: "#1D5E7A", presence: kart, favorite: true),
                    OnlinePlayer(key: .nextendo(1003), username: "kaito", name: "Kaito", friendCode: "7712-5530-1209", color: "#6B3A5C", presence: OnlinePresence(status: .online)),
                    OnlinePlayer(key: .nextendo(1004), username: "rin", name: "", friendCode: "3390-1182-4410", color: "#3F6B3A")
                ],
                requests: [OnlinePlayer(key: .nextendo(1005), username: "haru", name: "Haru", friendCode: "5521-8830-1127", color: "#7A5A1D")],
                sent: [OnlinePlayer(key: .nextendo(1006), username: "noa", name: "Noa", friendCode: "9031-4472-0086", color: "#3A4A7A")]),
            blocked: [OnlinePlayer(key: .nextendo(1007), username: "spam", friendCode: "0000-1111-2222")],
            played: [PlayedGame(titleID: "0400C3F00006E000", name: "Mario Kart World", seconds: 41 * 3600, lastPlayed: now),
                     PlayedGame(titleID: "0100000000010000", name: "Super Mario Odyssey", seconds: 18 * 3600, lastPlayed: now - 9 * day)])
    }
}
