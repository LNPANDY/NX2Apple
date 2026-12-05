import Foundation

/// What a player is doing, as their friends see it.
public struct NextendoPresence: Equatable, Sendable {
    public enum Status: Int, Sendable {
        case offline = 0, online = 1, playing = 2
    }

    public var status: Status
    /// The game's 16-digit title ID, empty when none.
    public var titleID: String
    /// The game's name as Nextendo knows it, empty when it does not.
    public var game: String
    /// The game's own line under its name (a mode, a course), empty for none.
    public var detail: String

    public init(status: Status, titleID: String = "", game: String = "", detail: String = "") {
        self.status = status
        self.titleID = titleID
        self.game = game
        self.detail = detail
    }

    public static let offline = NextendoPresence(status: .offline)

    init(_ json: NextendoJSON?) {
        guard let json else { self = .offline; return }
        let status = Status(rawValue: json.int("status") ?? 0) ?? .online
        self.init(status: status, titleID: json.string("app_id") ?? "", game: json.string("jeu") ?? "",
                  detail: json.string("app_detail")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }
}

/// A Nextendo player: the signed-in one, a friend, someone who asked or was asked to be one, or a blocked player.
public struct NextendoPlayer: Identifiable, Equatable, Sendable {
    public var pid: Int
    public var username: String
    /// The display name, empty when the player has not set one.
    public var name: String
    public var friendCode: String
    /// The profile's colour (#RRGGBB), behind the avatar.
    public var color: String?
    public var presence: NextendoPresence
    public var favorite: Bool
    public var since: Date?

    public init(pid: Int, username: String, name: String = "", friendCode: String = "", color: String? = nil,
                presence: NextendoPresence = .offline, favorite: Bool = false, since: Date? = nil) {
        self.pid = pid
        self.username = username
        self.name = name
        self.friendCode = friendCode
        self.color = color
        self.presence = presence
        self.favorite = favorite
        self.since = since
    }

    public var id: Int { pid }
    public var displayName: String { name.isEmpty ? username : name }

    init?(_ json: NextendoJSON) {
        guard let pid = json.int("pid") else { return nil }
        self.init(pid: pid, username: json.string("username") ?? "", name: json.string("name") ?? json.string("display_name") ?? "",
                  friendCode: json.string("friend_code") ?? "", color: json.string("color"), presence: NextendoPresence(json.object("presence")),
                  favorite: json.bool("favorite") ?? false, since: json.date("since"))
    }
}

/// The friends, the requests the player has received and the ones they have sent.
public struct NextendoFriendList: Equatable, Sendable {
    public var friends: [NextendoPlayer]
    public var requests: [NextendoPlayer]
    public var sent: [NextendoPlayer]

    public init(friends: [NextendoPlayer] = [], requests: [NextendoPlayer] = [], sent: [NextendoPlayer] = []) {
        self.friends = friends
        self.requests = requests
        self.sent = sent
    }

    /// Favourites first, then who is playing, who is online and who is not, each by name.
    public var sortedFriends: [NextendoPlayer] {
        friends.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.presence.status != $1.presence.status { return $0.presence.status.rawValue > $1.presence.status.rawValue }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
}

/// A game in a play history.
public struct NextendoPlayed: Identifiable, Equatable, Sendable {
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
