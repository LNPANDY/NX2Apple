import Foundation

/// What a player can do with another one in the friend list.
public enum NextendoFriendAction: String, CaseIterable, Sendable {
    case accept, decline, remove, block, unblock

    var endpoint: NextendoEndpoint {
        switch self {
        case .accept: return .accept
        case .decline: return .decline
        case .remove: return .remove
        case .block: return .block
        case .unblock: return .unblock
        }
    }
}

/// The account routes of the friends features, each with a website access token (NextendoSession.authorized).
extension NextendoAPI {
    /// The signed-in player, with their presence.
    public func me(access: String) async throws -> NextendoPlayer {
        let j = try await call(.me, method: "GET", bearer: access)
        guard let account = j.object("account"), var me = NextendoPlayer(account) else { throw NextendoError.badResponse }
        me.presence = NextendoPresence(j.object("presence"))
        return me
    }

    public func friends(access: String) async throws -> NextendoFriendList {
        let j = try await call(.friends, method: "GET", query: [URLQueryItem(name: "images", value: "0")], bearer: access)
        return NextendoFriendList(friends: j.list("friends").compactMap(NextendoPlayer.init),
                                  requests: j.list("requests").compactMap(NextendoPlayer.init),
                                  sent: j.list("sent").compactMap(NextendoPlayer.init))
    }

    public func blocked(access: String) async throws -> [NextendoPlayer] {
        try await call(.blocked, method: "GET", bearer: access).list("blocked").compactMap(NextendoPlayer.init)
    }

    /// Asks the owner of `friendCode` to be friends (NextendoError.http 404: no such code, 400: the player's own, 409: a list is full).
    public func sendRequest(friendCode: String, access: String) async throws {
        _ = try await call(.friends, json: ["friend_code": friendCode], bearer: access)
    }

    public func perform(_ action: NextendoFriendAction, pid: Int, access: String) async throws {
        _ = try await call(action.endpoint, json: ["pid": pid], bearer: access)
    }

    public func setFavorite(_ favorite: Bool, pid: Int, access: String) async throws {
        _ = try await call(.favorite, json: ["pid": pid, "favorite": favorite], bearer: access)
    }

    /// The play history of a friend, or the player's own when `pid` is nil.
    public func history(of pid: Int?, access: String) async throws -> [NextendoPlayed] {
        let j = if let pid {
            try await call(.friendHistory, method: "GET", query: [URLQueryItem(name: "pid", value: String(pid))], bearer: access)
        } else {
            try await call(.history, method: "GET", bearer: access)
        }
        return j.list("history").compactMap(NextendoPlayed.init)
    }

    /// Shows the player's friends what they are doing (presence scope). Nextendo forgets it after 90 seconds.
    public func publish(_ presence: NextendoPresence, access: String) async throws {
        _ = try await call(.presence, json: ["status": presence.status.rawValue, "app_id": presence.titleID,
                                             "app_detail": String(presence.detail.prefix(64)), "platform": "emulator"], bearer: access)
    }

    /// A player's picture. It needs no token.
    public func avatarURL(pid: Int) -> URL {
        var address = URLComponents(url: url(.avatar), resolvingAgainstBaseURL: false)!
        address.queryItems = [URLQueryItem(name: "pid", value: String(pid))]
        return address.url!
    }
}
