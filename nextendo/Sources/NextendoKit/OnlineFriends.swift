import Combine
import Foundation
import BurrowKit

/// The friends pages' one view of the player's friends: those of the fork's own network, always there, and a Nextendo server's
/// while the player is signed in to one. Each action goes to the network the player belongs to.
@MainActor
public final class OnlineFriends: ObservableObject {
    public static let shared = OnlineFriends()

    @Published public private(set) var me: OnlinePlayer?
    /// The invite link that adds the player as a friend on the fork's own network.
    @Published public private(set) var invite = ""
    /// The player on the Nextendo server while signed in.
    @Published public private(set) var nextendoMe: OnlinePlayer?
    @Published public private(set) var list = FriendList()
    @Published public private(set) var blocked: [OnlinePlayer] = []
    @Published public private(set) var played: [PlayedGame] = []
    @Published public private(set) var histories: [PlayerKey: [PlayedGame]] = [:]
    @Published public private(set) var loading = false
    @Published public private(set) var notice: NextendoNotice?

    public let p2p: P2PFriends
    public let nextendo: NextendoFriends
    private let live: Bool
    private var watching: AnyCancellable?

    public init(p2p: P2PFriends = .shared, nextendo: NextendoFriends = .shared) {
        self.p2p = p2p
        self.nextendo = nextendo
        live = true
        watching = p2p.objectWillChange.merge(with: nextendo.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.gather() }
        gather()
    }

    /// Friends as they are, for the design gallery and the captures: it never asks anyone.
    public init(showing me: OnlinePlayer, invite: String, list: FriendList, blocked: [OnlinePlayer] = [],
                played: [PlayedGame] = [], histories: [PlayerKey: [PlayedGame]] = [:]) {
        p2p = P2PFriends(secrets: NextendoStores.none, defaults: UserDefaults(suiteName: "nextendo.preview") ?? .standard)
        nextendo = NextendoFriends.sample()
        live = false
        self.me = me
        self.invite = invite
        self.list = list
        self.blocked = blocked
        self.played = played
        self.histories = histories
    }

    public var serverName: String { nextendo.session.server.name }

    public func avatarURL(_ player: OnlinePlayer) -> URL? {
        player.key.nextendo == nil ? nil : nextendo.avatarURL(player)
    }

    public func reload() async {
        guard live, !loading else { return }
        loading = true
        defer { loading = false }
        async let own: Void = p2p.reload()
        async let server: Void = nextendo.reload()
        _ = await (own, server)
    }

    /// Adds a friend by invite link on the fork's network, or by friend code on the Nextendo server while signed in.
    public func sendRequest(_ address: String) async -> Bool {
        guard live else { return false }
        if invitePlayer(link: address) != nil || !nextendo.session.signedIn {
            return await p2p.sendRequest(invite: address)
        }
        return await nextendo.sendRequest(friendCode: address)
    }

    public func perform(_ action: NextendoFriendAction, on player: OnlinePlayer) async {
        guard live else { return }
        switch player.key {
        case .p2p: await p2p.perform(action, on: player)
        case .nextendo: await nextendo.perform(action, on: player)
        }
    }

    public func setFavorite(_ favorite: Bool, for player: OnlinePlayer) async {
        guard live else { return }
        switch player.key {
        case .p2p: p2p.setFavorite(favorite, for: player)
        case .nextendo: await nextendo.setFavorite(favorite, for: player)
        }
    }

    /// A Nextendo friend's play history: the fork's network keeps none.
    public func loadHistory(of player: OnlinePlayer) async {
        guard live, player.key.nextendo != nil else { return }
        await nextendo.loadHistory(of: player)
    }

    public func dismissNotice() {
        p2p.notice = nil
        nextendo.notice = nil
    }

    private func gather() {
        me = p2p.me
        invite = p2p.invite
        nextendoMe = nextendo.me
        list = FriendList(friends: p2p.list.friends + nextendo.list.friends,
                          requests: p2p.list.requests + nextendo.list.requests,
                          sent: p2p.list.sent + nextendo.list.sent)
        blocked = p2p.blocked + nextendo.blocked
        played = nextendo.played
        histories = Dictionary(uniqueKeysWithValues: nextendo.histories.map { (PlayerKey.nextendo($0.key), $0.value) })
        notice = p2p.notice ?? nextendo.notice
    }
}
