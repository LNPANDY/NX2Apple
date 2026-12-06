import Foundation

extension OnlineFriends {
    public static func sample() -> OnlineFriends {
        let kart = OnlinePresence(status: .playing, titleID: "0400C3F00006E000", game: "Mario Kart World", detail: "Knockout Tour",
                                  room: "nx2a-online://room/0400C3F00006E000/K7P4-QX2M-9TDA")
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        func own(_ id: String, _ name: String, _ code: String, _ animal: String? = nil, presence: OnlinePresence = .offline,
                 favorite: Bool = false) -> OnlinePlayer {
            OnlinePlayer(key: .p2p(id), username: name, friendCode: code, color: AvatarAnimals.color(forKey: id), presence: presence,
                         favorite: favorite, avatar: animal.map(OnlineAvatar.animal))
        }
        return OnlineFriends(
            showing: own("sakura", "Sakura", "4821-0937-5512", "Otter", presence: OnlinePresence(status: .online)),
            invite: "nx2a-online://friend/sakura",
            list: FriendList(
                friends: [
                    own("mio", "Mio", "1180-2231-9043", "Fox", presence: kart, favorite: true),
                    own("kaito", "Kaito", "7712-5530-1209", "Panda", presence: OnlinePresence(status: .online)),
                    OnlinePlayer(key: .nextendo(1004), username: "rin", friendCode: "3390-1182-4410", color: "#3F6B3A")
                ],
                requests: [own("haru", "Haru", "5521-8830-1127", "Penguin")],
                sent: [own("noa", "Noa", "9031-4472-0086", "Owl")]),
            blocked: [own("spam", "spam", "0000-1111-2222")],
            played: [PlayedGame(titleID: "0400C3F00006E000", name: "Mario Kart World", seconds: 41 * 3600, lastPlayed: now),
                     PlayedGame(titleID: "0100000000010000", name: "Super Mario Odyssey", seconds: 18 * 3600, lastPlayed: now - 9 * 86_400)])
    }
}

extension P2PFriends {
    public static func sample(hosting: Bool?) -> P2PFriends {
        let friends = P2PFriends(showing: OnlinePlayer(key: .p2p("sakura"), username: "Sakura", name: "Sunny Otter",
                                                       color: AvatarAnimals.color(forKey: "sakura"), avatar: .animal("Otter")))
        if let hosting {
            let members = hosting
                ? [RoomMember(id: "kaito", name: "Kaito", host: false, connected: true), RoomMember(id: "haru", name: "Haru", host: false, connected: false)]
                : [RoomMember(id: "mio", name: "Mio", host: true, connected: true), RoomMember(id: "kaito", name: "Kaito", host: false, connected: true)]
            friends.room = OnlineRoom(titleID: "0400C3F00006E000", code: "K7P4-QX2M-9TDA", hosting: hosting, players: 2, members: members)
        }
        return friends
    }
}

extension P2PFriends {
    public static func sampleSetup() -> P2PFriends { P2PFriends(showing: nil, phase: .needsSetup) }

    public static func sampleLinking(words: Bool) -> P2PFriends {
        let friends = P2PFriends(showing: nil, phase: .needsSetup)
        friends.showSample(linking: Linking(code: "7KQ4-M2XD", link: "nx2a-online://link/7kq4m2xd/sample",
                                            words: words ? ["harbor", "violet", "pencil", "summit"] : []))
        return friends
    }

    public static func sampleDevices() -> P2PFriends {
        P2PFriends(showing: OnlinePlayer(key: .p2p("sakura"), username: "Sakura", name: "Sunny Otter", color: AvatarAnimals.color(forKey: "sakura"),
                                         avatar: .animal("Otter")),
                   devices: [OnlineDevice(device: "mac", label: "MacBook Pro", added: 1_796_000_000, this: true, keeper: true),
                             OnlineDevice(device: "phone", label: "iPhone", added: 1_796_400_000, this: false, keeper: false)],
                   recoveryPhrase: "maple orbit candle velvet ridge harbor lantern pocket meadow silver thistle anchor "
                       + "cobalt willow ember prairie quartz saddle tunnel violet whisper zephyr acorn breeze")
    }
}
