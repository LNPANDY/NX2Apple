import Foundation

@MainActor
public enum OnlineLinks {
    public static var play: (@MainActor (String) -> Void)?

    public static func join(_ link: String, friends: P2PFriends = .shared) async {
        guard await friends.joinRoom(link), let room = friends.room else { return }
        play?(room.titleID)
    }

    @discardableResult
    public static func open(_ url: URL, friends: P2PFriends = .shared) -> Bool {
        guard url.scheme?.lowercased() == "nx2a-online" else { return false }
        switch url.host?.lowercased() {
        case "room":
            Task { await join(url.absoluteString, friends: friends) }
        case "friend":
            Task { await friends.sendRequest(invite: url.absoluteString) }
        case "link":
            Task {
                await friends.open()
                guard friends.ready, friends.keeper else { return }
                await friends.addDevice(code: url.absoluteString)
            }
        default:
            return false
        }
        return true
    }
}
