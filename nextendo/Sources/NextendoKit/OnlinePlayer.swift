import Foundation

public struct OnlinePresence: Equatable, Sendable {
    public enum Status: Int, Sendable {
        case offline = 0, online = 1, playing = 2
    }

    public var status: Status
    public var titleID: String
    public var game: String
    public var detail: String
    public var room: String?

    public init(status: Status, titleID: String = "", game: String = "", detail: String = "", room: String? = nil) {
        self.status = status
        self.titleID = titleID
        self.game = game
        self.detail = detail
        self.room = room
    }

    public static let offline = OnlinePresence(status: .offline)

    init(_ json: NextendoJSON?) {
        guard let json else { self = .offline; return }
        let status = Status(rawValue: json.int("status") ?? 0) ?? .online
        self.init(status: status, titleID: json.string("app_id") ?? "", game: json.string("jeu") ?? "",
                  detail: json.string("app_detail")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }
}

public enum PlayerKey: Hashable, Sendable {
    case nextendo(Int)
    case p2p(String)

    public var nextendo: Int? {
        if case .nextendo(let pid) = self { pid } else { nil }
    }

    public var p2p: String? {
        if case .p2p(let id) = self { id } else { nil }
    }

    public var tag: String {
        switch self {
        case .nextendo(let pid): "n\(pid)"
        case .p2p(let id): "p\(id)"
        }
    }
}

public struct OnlinePlayer: Identifiable, Equatable, Sendable {
    public var key: PlayerKey
    public var username: String
    public var name: String
    public var friendCode: String
    public var color: String?
    public var presence: OnlinePresence
    public var favorite: Bool
    public var since: Date?
    public var avatar: OnlineAvatar?
    public var muted = false

    public init(key: PlayerKey, username: String, name: String = "", friendCode: String = "", color: String? = nil,
                presence: OnlinePresence = .offline, favorite: Bool = false, since: Date? = nil, avatar: OnlineAvatar? = nil) {
        self.key = key
        self.username = username
        self.name = name
        self.friendCode = friendCode
        self.color = color
        self.presence = presence
        self.favorite = favorite
        self.since = since
        self.avatar = avatar
    }

    public var id: PlayerKey { key }
    public var displayName: String { name.isEmpty ? username : name }

    init?(_ json: NextendoJSON) {
        guard let pid = json.int("pid") else { return nil }
        self.init(key: .nextendo(pid), username: json.string("username") ?? "",
                  name: json.string("name") ?? json.string("display_name") ?? "", friendCode: json.string("friend_code") ?? "",
                  color: json.string("color"), presence: OnlinePresence(json.object("presence")),
                  favorite: json.bool("favorite") ?? false, since: json.date("since"))
    }
}

public struct FriendList: Equatable, Sendable {
    public var friends: [OnlinePlayer]
    public var requests: [OnlinePlayer]
    public var sent: [OnlinePlayer]

    public init(friends: [OnlinePlayer] = [], requests: [OnlinePlayer] = [], sent: [OnlinePlayer] = []) {
        self.friends = friends
        self.requests = requests
        self.sent = sent
    }

    public var sortedFriends: [OnlinePlayer] {
        friends.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.presence.status != $1.presence.status { return $0.presence.status.rawValue > $1.presence.status.rawValue }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
}

public struct PlayedGame: Identifiable, Equatable, Sendable {
    public var titleID: String
    public var name: String
    public var icon: URL?
    public var seconds: Int
    public var lastPlayed: Date?

    public init(titleID: String, name: String, icon: URL? = nil, seconds: Int, lastPlayed: Date? = nil) {
        self.titleID = titleID
        self.name = name
        self.icon = icon
        self.seconds = seconds
        self.lastPlayed = lastPlayed
    }

    public var id: String { titleID }

    init?(_ json: NextendoJSON) {
        guard let titleID = json.string("title_id") else { return nil }
        let icon = json.string("icon").flatMap(URL.init(string:)).flatMap { ["https", "http", "data"].contains($0.scheme) ? $0 : nil }
        self.init(titleID: titleID, name: json.string("name") ?? titleID, icon: icon, seconds: json.int("seconds") ?? 0,
                  lastPlayed: json.date("last_played"))
    }
}
