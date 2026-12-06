import Foundation
import BurrowKit

public struct OnlineRoom: Equatable, Sendable {
    public var titleID: String
    public var code: String
    public var hosting: Bool
    public var players: Int
    public var members: [RoomMember] = []

    public init(titleID: String, code: String, hosting: Bool, players: Int, members: [RoomMember] = []) {
        self.titleID = titleID
        self.code = code
        self.hosting = hosting
        self.players = players
        self.members = members
    }

    public var link: String { "nx2a-online://room/\(titleID.uppercased())/\(code)" }

    public static func read(_ text: String, titleID: String? = nil) -> (titleID: String, code: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "nx2a-online://room/"
        if text.lowercased().hasPrefix(prefix) {
            let parts = text.dropFirst(prefix.count).split(separator: "/").map(String.init)
            guard parts.count == 2, parts[0].count == 16, UInt64(parts[0], radix: 16) != nil, let code = normalized(parts[1]) else { return nil }
            return (parts[0].uppercased(), code)
        }
        guard let titleID, let code = normalized(text) else { return nil }
        return (titleID.uppercased(), code)
    }

    static func makeCode() -> String {
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")
        let letters = (0..<12).map { _ in alphabet.randomElement()! }
        return stride(from: 0, to: 12, by: 4).map { String(letters[$0..<$0 + 4]) }.joined(separator: "-")
    }

    static func normalized(_ code: String) -> String? {
        let letters = code.uppercased().filter { $0.isLetter || $0.isNumber }
        guard letters.count == 12 else { return nil }
        return stride(from: 0, to: 12, by: 4).map { i in String(letters.dropFirst(i).prefix(4)) }.joined(separator: "-")
    }
}

public struct RoomMember: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var host: Bool
    public var connected: Bool
    public var slot: UInt16

    public init(id: String, name: String, host: Bool, connected: Bool, slot: UInt16 = 0) {
        self.id = id
        self.slot = slot
        self.name = name
        self.host = host
        self.connected = connected
    }
}

extension P2PFriends {
    @discardableResult
    public func hostRoom(titleID: String, game: String = "") async -> Bool {
        leaveRoom()
        await open()
        guard let burrow else { notice = .unreachable; return false }
        let titleID = titleID.uppercased()
        let code = OnlineRoom.makeCode()
        do {
            let opened = try await burrow.roomHost(name: name, secret: try await roomSecret(topic: titleID, passphrase: code))
            try await burrow.node().publishRoom(topic: titleID, passphrase: code)
            try attach(opened, OnlineRoom(titleID: titleID, code: code, hosting: true, players: 0))
            bridge?.say("opened the room \(code)")
            if NextendoPresenceFeed.shared.visibility == .playing {
                await share(OnlinePresence(status: .playing, titleID: titleID, game: game))
            }
            return true
        } catch {
            notice = .unreachable
            return false
        }
    }

    @discardableResult
    public func joinRoom(_ text: String, titleID: String? = nil) async -> Bool {
        guard let read = OnlineRoom.read(text, titleID: titleID) else { notice = .noRoom; return false }
        leaveRoom()
        await open()
        guard let burrow else { notice = .unreachable; return false }
        guard let host = await burrow.node().findRoom(topic: read.titleID, passphrase: read.code) else { notice = .noRoom; return false }
        do {
            let joined = try await burrow.roomJoin(host: host, name: name, secret: try await roomSecret(topic: read.titleID, passphrase: read.code))
            try attach(joined, OnlineRoom(titleID: read.titleID, code: read.code, hosting: false, players: 1))
            bridge?.say("joined the room \(read.code)")
            return true
        } catch {
            notice = .unreachable
            return false
        }
    }

    public func leaveRoom() {
        let hosted = room?.hosting == true
        roomKeeper?.cancel()
        roomKeeper = nil
        bridge?.close()
        bridge = nil
        room = nil
        defaults.removeObject(forKey: Self.roomKey)
        if let burrow { Task { _ = await burrow.roomLeave() } }
        if hosted, let lastShared { Task { await share(lastShared) } }
    }

    public func roomEnvironment(titleID: String) -> [String: String]? {
        guard let room, room.titleID == titleID.uppercased() else { return nil }
        return bridge?.environment
    }

    private static let roomKey = "p2p.room"

    private func attach(_ opened: BurrowRoom, _ room: OnlineRoom) throws {
        bridge = try VlanBridge(room: opened)
        self.room = room
        members(of: opened)
        if room.hosting {
            defaults.set([room.titleID, room.code], forKey: Self.roomKey)
            roomKeeper = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
                    guard let self, let burrow = self.burrow, self.room?.hosting == true else { return }
                    try? await burrow.node().publishRoom(topic: room.titleID, passphrase: room.code)
                }
            }
        }
    }

    private func members(of opened: BurrowRoom) {
        let mine = opened.slot()
        let members = opened.members().filter { $0.slot != mine }
            .map { RoomMember(id: $0.person, name: $0.name, host: $0.host, connected: $0.connected, slot: $0.slot) }
        room?.members = members
        room?.players = members.filter(\.connected).count
    }

    func roomEvent(_ event: BurrowRoomEvent) {
        guard let bridge else { return }
        switch event {
        case .joined(_, let name): bridge.say("\(name) joined")
        case .back(_, let name): bridge.say("\(name) is back")
        case .away(_, let name): bridge.say("\(name) dropped, keeping their place for a minute")
        case .left(_, let name): bridge.say("\(name) left")
        case .path(let slot, let relayed):
            let who = room?.members.first(where: { $0.slot == slot })?.name ?? "slot \(slot)"
            bridge.say("path to \(who): \(relayed ? "relayed" : "direct")")
        case .reconnecting(let reason): bridge.say("reconnecting: \(reason)")
        case .reconnected(let seconds): bridge.say(String(format: "reconnected after %.1f s", seconds))
        case .ended(let reason):
            bridge.say("the room ended: \(reason)")
            leaveRoom()
            notice = .roomClosed
            return
        }
        Task { [weak self] in
            guard let self, let opened = await self.burrow?.room() else { return }
            self.members(of: opened)
        }
    }

    func roomOpenedAgain() async {
        guard let burrow, let opened = await burrow.room() else { return }
        guard let kept = defaults.stringArray(forKey: Self.roomKey), kept.count == 2 else {
            _ = await burrow.roomLeave()
            return
        }
        do {
            try attach(opened, OnlineRoom(titleID: kept[0], code: kept[1], hosting: true, players: 0))
            try? await burrow.node().publishRoom(topic: kept[0], passphrase: kept[1])
        } catch {
            _ = await burrow.roomLeave()
        }
    }
}

extension P2PFriends {
    public func player(for member: RoomMember) -> OnlinePlayer {
        var player = list.friends.first { $0.key.p2p == member.id }
            ?? OnlinePlayer(key: .p2p(member.id), username: member.name, friendCode: (try? personFriendCode(id: member.id)) ?? "",
                            color: AvatarAnimals.color(forKey: member.id))
        player.presence = member.connected ? OnlinePresence(status: .online) : .offline
        return player
    }
}
