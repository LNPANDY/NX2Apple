import Foundation

/// The fork's links, opened from anywhere: `nx2a-online://room/<title ID>/<code>` joins that room, `nx2a-online://friend/<key>` sends
/// that player a friend request. The game then starts as usual (a room's environment goes to it, NextendoSession.launchEnvironment).
@MainActor
public enum OnlineLinks {
    /// Starts a game by title ID, set by the launcher that can: a room joined from a link or a friend's row then plays at once.
    public static var play: (@MainActor (String) -> Void)?

    /// Joins a room by its link, then starts its game when the launcher said how.
    public static func join(_ link: String, friends: P2PFriends = .shared) async {
        guard await friends.joinRoom(link), let room = friends.room else { return }
        play?(room.titleID)
    }

    /// True when `url` is one of the fork's links: it is handled in the background, and what happens shows in P2PFriends.
    @discardableResult
    public static func open(_ url: URL, friends: P2PFriends = .shared) -> Bool {
        guard url.scheme?.lowercased() == "nx2a-online" else { return false }
        switch url.host?.lowercased() {
        case "room":
            Task { await join(url.absoluteString, friends: friends) }
            return true
        case "friend":
            Task { await friends.sendRequest(invite: url.absoluteString) }
            return true
        default:
            return false
        }
    }
}
