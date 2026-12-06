import Foundation
import BurrowKit

/// Friends on the fork's own network: no account and no server. The player is a key made on the device the first time, friends
/// are added by an invite link (or its QR code) and talk to each other directly. A request to a player who is offline also waits in
/// their mailbox on the DHT. The lists are this device's own, kept in the app's folder.
@MainActor
public final class P2PFriends: ObservableObject {
    public static let shared = P2PFriends()

    @Published public private(set) var me: OnlinePlayer?
    @Published public private(set) var invite = ""
    @Published public private(set) var list = FriendList()
    @Published public private(set) var blocked: [OnlinePlayer] = []
    @Published public var notice: NextendoNotice?
    /// The room this player hosts or joined (P2PRooms.swift).
    @Published public internal(set) var room: OnlineRoom?
    var current: BurrowRoom?
    var roomKeeper: Task<Void, Never>?
    /// What was shared last, shared again without the room once the room closes.
    var lastShared: OnlinePresence?

    private let folder: URL
    private let secrets: NextendoTokenStore
    private let defaults: UserDefaults
    var player: BurrowPlayer?
    var node: BurrowNode?
    var records: BurrowRecords?
    private var stored = Stored()
    private var presences: [String: OnlinePresence] = [:]
    private var inbox: Task<Void, Never>?
    private var starting: Task<Void, Never>?

    public init(folder: URL = NextendoStores.appFolder(), secrets: NextendoTokenStore? = nil, defaults: UserDefaults = .standard) {
        self.folder = folder
        self.secrets = secrets ?? Self.platformSecrets()
        self.defaults = defaults
    }

    /// The player's name as friends see it: the one they chose, else a friendly one made up for them, never the device's account name.
    public var name: String {
        get { defaults.string(forKey: "p2p.name") ?? suggestedName }
        set {
            let name = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            defaults.set(String(name.prefix(32)), forKey: "p2p.name")
            objectWillChange.send()
            refresh()
        }
    }

    /// True until the player keeps or changes the suggested name: the friends screen asks first.
    public var needsName: Bool { defaults.string(forKey: "p2p.name") == nil }

    /// A made-up name to start with, the same until the player chooses.
    public var suggestedName: String {
        if let kept = defaults.string(forKey: "p2p.suggestion") { return kept }
        let made = "\(Self.adjectives.randomElement()!) \(Self.animals.randomElement()!)"
        defaults.set(made, forKey: "p2p.suggestion")
        return made
    }

    private static let adjectives = ["Sunny", "Lucky", "Brave", "Cosy", "Swift", "Merry", "Clever", "Gentle", "Bouncy", "Sleepy", "Jolly", "Mighty"]
    private static let animals = ["Otter", "Panda", "Fox", "Koala", "Penguin", "Owl", "Rabbit", "Turtle", "Squid", "Hedgehog", "Dolphin", "Lynx"]

    /// Makes or reads the player's key, starts the node, reads the mailbox and listens to friends. Again only after a failure.
    public func reload() async {
        if starting == nil { starting = Task { await start() } }
        await starting?.value
        guard let records, let player else { return }
        var read = false
        for letter in await records.collect(me: player) where letter.sent > stored.letters[letter.from, default: 0] {
            stored.letters[letter.from] = letter.sent
            read = true
            if let message = Letter(letter.body) { receive(message, from: letter.from) }
        }
        if read { save() }
    }

    /// Sends a friend request to the player an invite link names. True when it went out or waits in their mailbox.
    public func sendRequest(invite link: String) async -> Bool {
        guard let id = invitePlayer(link: link) else { notice = .notAnInvite; return false }
        guard id != player?.id() else { notice = .ownFriendCode; return false }
        if needsName { name = suggestedName }
        await reload()
        stored.sent[id] = Stored.Friend(name: "", since: Date())
        save()
        return await deliver(.request(name: name), letter: .request(name: name), to: id)
    }

    public func perform(_ action: NextendoFriendAction, on friend: OnlinePlayer) async {
        guard let id = friend.key.p2p else { return }
        switch action {
        case .accept:
            let asked = stored.requests.removeValue(forKey: id)
            stored.friends[id] = Stored.Friend(name: asked?.name ?? friend.name, since: Date())
            save()
            await deliver(.accept(name: name), letter: .accept(name: name), to: id)
        case .decline:
            stored.requests[id] = nil
            save()
            try? await node?.send(to: id, message: .decline)
        case .remove:
            stored.friends[id] = nil
            save()
            try? await node?.send(to: id, message: .remove)
        case .block:
            stored.friends[id] = nil
            stored.requests[id] = nil
            stored.sent[id] = nil
            stored.blocked[id] = Stored.Friend(name: friend.name, since: Date())
            save()
        case .unblock:
            stored.blocked[id] = nil
            save()
        }
    }

    public func setFavorite(_ favorite: Bool, for friend: OnlinePlayer) {
        guard let id = friend.key.p2p, stored.friends[id] != nil else { return }
        stored.friends[id]?.favorite = favorite
        save()
    }

    /// Tells the friends who are online what the player is doing.
    public func share(_ presence: OnlinePresence) async {
        lastShared = presence
        guard let node else { return }
        let message: Presence = switch presence.status {
        case .offline: .offline
        case .online: .online
        case .playing: .playing(titleId: UInt64(presence.titleID, radix: 16) ?? 0, game: presence.game,
                                room: room.flatMap { $0.hosting && $0.titleID == presence.titleID.uppercased() ? $0.link : nil })
        }
        for id in stored.friends.keys {
            try? await node.send(to: id, message: .presence(message))
        }
    }

    /// The host of a room of `titleID` that has `passphrase`, nil when there is none.
    public func findRoom(_ titleID: UInt64, passphrase: String) async -> String? {
        await reload()
        return await records?.findRoom(titleId: titleID, passphrase: passphrase)
    }

    public func openRoom(_ titleID: UInt64, passphrase: String) async {
        await reload()
        guard let records, let player else { return }
        do { try await records.openRoom(titleId: titleID, passphrase: passphrase, host: player) } catch { notice = .unreachable }
    }

    // MARK: Starting

    private func start() async {
        do {
            let player = try secrets.load().flatMap { Data(base64Encoded: $0) }.map { try BurrowPlayer.fromSecret(secret: $0) } ?? {
                let made = BurrowPlayer.generate()
                secrets.save(made.secret().base64EncodedString())
                return made
            }()
            self.player = player
            invite = player.invite()
            stored = Stored.read(from: file)
            refresh()
            let node = try await BurrowNode.start(player: player, relays: P2PRelays.load(in: folder))
            self.node = node
            records = try await BurrowRecords.start()
            inbox = Task { [weak self] in
                while let message = await node.nextMessage() {
                    self?.receive(message.message, from: message.from)
                }
            }
            notice = nil
        } catch {
            notice = .unreachable
            starting = nil
        }
    }

    private var file: URL { folder.appendingPathComponent("p2p-friends.json") }

    private static func platformSecrets() -> NextendoTokenStore {
        #if os(macOS)
        NextendoFileTokenStore(url: NextendoStores.appFolder().appendingPathComponent("p2p.key"))
        #else
        NextendoKeychainTokenStore(service: "\(Bundle.main.bundleIdentifier ?? "NextendoKit").p2p")
        #endif
    }

    // MARK: Messages

    @discardableResult
    private func deliver(_ message: Message, letter: Letter, to id: String) async -> Bool {
        do {
            try await node?.send(to: id, message: message)
            notice = nil
            return true
        } catch {
            guard let records, let player else { notice = .unreachable; return false }
            do {
                try await records.post(from: player, to: id, body: letter.body)
                notice = nil
                return true
            } catch {
                notice = .unreachable
                return false
            }
        }
    }

    private func receive(_ message: Message, from id: String) {
        guard stored.blocked[id] == nil else { return }
        switch message {
        case .request(let name):
            if stored.sent.removeValue(forKey: id) != nil {
                stored.friends[id] = Stored.Friend(name: name, since: Date())
                Task { await deliver(.accept(name: self.name), letter: .accept(name: self.name), to: id) }
            } else if stored.friends[id] == nil {
                stored.requests[id] = Stored.Friend(name: name, since: Date())
            }
        case .accept(let name):
            guard stored.sent.removeValue(forKey: id) != nil || stored.friends[id] != nil else { return }
            stored.friends[id] = Stored.Friend(name: name, since: stored.friends[id]?.since ?? Date(),
                                               favorite: stored.friends[id]?.favorite ?? false)
        case .decline:
            stored.sent[id] = nil
        case .remove:
            stored.friends[id] = nil
            presences[id] = nil
        case .presence(let presence):
            guard stored.friends[id] != nil else { return }
            presences[id] = switch presence {
            case .offline: .offline
            case .online: OnlinePresence(status: .online)
            case .playing(let titleID, let game, let room):
                OnlinePresence(status: .playing, titleID: String(format: "%016llX", titleID), game: game,
                               room: room.flatMap { OnlineRoom.read($0) != nil ? $0 : nil })
            }
            refresh()
            return
        }
        save()
    }

    /// Deletes this device's key, the friend list and the chosen name. The next use of the online features makes a new identity.
    /// What was published on the DHT expires by itself within hours, as nothing republishes it.
    public func forget() async {
        leaveRoom()
        await starting?.value
        inbox?.cancel()
        inbox = nil
        await node?.close()
        node = nil
        records = nil
        player = nil
        starting = nil
        secrets.save(nil)
        try? FileManager.default.removeItem(at: file)
        defaults.removeObject(forKey: "p2p.name")
        defaults.removeObject(forKey: "p2p.suggestion")
        stored = Stored()
        presences = [:]
        lastShared = nil
        me = nil
        invite = ""
        list = FriendList()
        blocked = []
        notice = nil
    }

    // MARK: Lists

    private func save() {
        stored.write(to: file)
        refresh()
    }

    private func refresh() {
        guard let player else { return }
        me = OnlinePlayer(key: .p2p(player.id()), username: name, friendCode: player.friendCode(), color: nil,
                          presence: NextendoPresenceFeed.shared.visibility == .offline ? .offline : OnlinePresence(status: .online))
        list = FriendList(friends: players(stored.friends), requests: players(stored.requests), sent: players(stored.sent))
        blocked = players(stored.blocked)
    }

    private func players(_ friends: [String: Stored.Friend]) -> [OnlinePlayer] {
        friends.map { id, friend in
            OnlinePlayer(key: .p2p(id), username: friend.name.isEmpty ? (try? playerFriendCode(id: id)) ?? id : friend.name,
                         friendCode: (try? playerFriendCode(id: id)) ?? "", presence: presences[id] ?? .offline,
                         favorite: friend.favorite, since: friend.since)
        }
        .sorted { $0.since ?? .distantPast < $1.since ?? .distantPast }
    }
}

/// What a letter in the mailbox says: the messages that matter when the other player was offline.
enum Letter: Codable {
    case request(name: String)
    case accept(name: String)

    init?(_ body: Data) {
        guard let letter = try? JSONDecoder().decode(Letter.self, from: body) else { return nil }
        self = letter
    }

    var body: Data { (try? JSONEncoder().encode(self)) ?? Data() }
}

extension P2PFriends {
    private func receive(_ letter: Letter, from id: String) {
        switch letter {
        case .request(let name): receive(Message.request(name: name), from: id)
        case .accept(let name): receive(Message.accept(name: name), from: id)
        }
    }
}

/// The lists as the device keeps them, by player key.
struct Stored: Codable {
    struct Friend: Codable {
        var name: String
        var since: Date
        var favorite = false
    }

    var friends: [String: Friend] = [:]
    var requests: [String: Friend] = [:]
    var sent: [String: Friend] = [:]
    var blocked: [String: Friend] = [:]
    /// The newest letter read from each player, so a saved copy published again is not read twice.
    var letters: [String: UInt64] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        friends = try c.decodeIfPresent([String: Friend].self, forKey: .friends) ?? [:]
        requests = try c.decodeIfPresent([String: Friend].self, forKey: .requests) ?? [:]
        sent = try c.decodeIfPresent([String: Friend].self, forKey: .sent) ?? [:]
        blocked = try c.decodeIfPresent([String: Friend].self, forKey: .blocked) ?? [:]
        letters = try c.decodeIfPresent([String: UInt64].self, forKey: .letters) ?? [:]
    }

    static func read(from url: URL) -> Stored {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
    }

    func write(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
