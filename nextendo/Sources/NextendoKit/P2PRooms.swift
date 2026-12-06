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

    public init(id: String, name: String, host: Bool, connected: Bool) {
        self.id = id
        self.name = name
        self.host = host
        self.connected = connected
    }

    public var player: OnlinePlayer {
        OnlinePlayer(key: .p2p(id), username: name, friendCode: (try? playerFriendCode(id: id)) ?? "",
                     presence: connected ? OnlinePresence(status: .online) : .offline)
    }
}

extension P2PFriends {
    @discardableResult
    public func hostRoom(titleID: String, game: String = "") async -> Bool {
        leaveRoom()
        await reload()
        guard let node, let records, let player, let title = UInt64(titleID, radix: 16) else { notice = .unreachable; return false }
        do {
            let opened = try await BurrowRoom.host(node: node, name: name)
            let code = OnlineRoom.makeCode()
            try await records.openRoom(titleId: title, passphrase: code, host: player)
            settle(opened, OnlineRoom(titleID: titleID.uppercased(), code: code, hosting: true, players: 0)) {
                try? await records.openRoom(titleId: title, passphrase: code, host: player)
            }
            notice = nil
            if NextendoPresenceFeed.shared.visibility == .playing {
                await share(OnlinePresence(status: .playing, titleID: titleID.uppercased(), game: game))
            }
            return true
        } catch {
            notice = .unreachable
            return false
        }
    }

    @discardableResult
    public func joinRoom(_ text: String, titleID: String? = nil) async -> Bool {
        guard let read = OnlineRoom.read(text, titleID: titleID), let title = UInt64(read.titleID, radix: 16) else {
            notice = .noRoom
            return false
        }
        let (titleID, code) = (read.titleID, read.code)
        leaveRoom()
        await reload()
        guard let node, let records else { notice = .unreachable; return false }
        guard let host = await records.findRoom(titleId: title, passphrase: code) else { notice = .noRoom; return false }
        do {
            let joined = try await BurrowRoom.join(node: node, host: host, name: name)
            settle(joined, OnlineRoom(titleID: titleID, code: code, hosting: false, players: 1)) {}
            notice = nil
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
        current?.close()
        current = nil
        room = nil
        if hosted, let lastShared { Task { await share(lastShared) } }
    }

    public func roomEnvironment(titleID: String) -> [String: String]? {
        guard let room, let current, room.titleID == titleID.uppercased() else { return nil }
        return current.engineEnv()
    }

    private func settle(_ opened: BurrowRoom, _ room: OnlineRoom, refresh: @escaping @Sendable () async -> Void) {
        current = opened
        self.room = room
        roomKeeper = Task { [weak self] in
            var since = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let current = self.current, self.room != nil else { return }
                if current.ended() {
                    self.leaveRoom()
                    self.notice = .roomClosed
                    return
                }
                let me = self.player?.id()
                let members = current.members().filter { $0.id != me }
                    .map { RoomMember(id: $0.id, name: $0.name, host: $0.host, connected: $0.connected) }
                if self.room?.members != members {
                    self.room?.members = members
                    self.room?.players = members.filter(\.connected).count
                }
                if room.hosting, Date().timeIntervalSince(since) > 30 * 60 {
                    since = Date()
                    await refresh()
                }
            }
        }
    }
}
