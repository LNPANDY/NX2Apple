import Combine
import Foundation

/// The signed-in player's profile, friends, requests, blocks and play history, as the friends pages show them. Every change goes
/// to Nextendo first and the lists are read again after it, so they never show what Nextendo did not do.
@MainActor
public final class NextendoFriends: ObservableObject {
    public static let shared = NextendoFriends()

    @Published public private(set) var me: OnlinePlayer?
    @Published public private(set) var list = FriendList()
    @Published public private(set) var blocked: [OnlinePlayer] = []
    @Published public private(set) var played: [PlayedGame] = []
    /// The play histories of friends, read when one is opened.
    @Published public private(set) var histories: [Int: [PlayedGame]] = [:]
    @Published public private(set) var loading = false
    @Published public var notice: NextendoNotice?

    public let session: NextendoSession
    /// False for a store that only shows what it was given: it never asks Nextendo.
    private let live: Bool
    private var signedOut: AnyCancellable?

    public convenience init(session: NextendoSession = .shared) {
        self.init(session: session, live: true)
    }

    private init(session: NextendoSession, live: Bool) {
        self.session = session
        self.live = live
        signedOut = session.$account.filter { $0 == nil }.sink { [weak self] _ in self?.clear() }
    }

    /// A store that shows `me` and its lists as they are, for the design gallery and the captures.
    public convenience init(showing me: OnlinePlayer, list: FriendList, blocked: [OnlinePlayer] = [],
                            played: [PlayedGame] = [], histories: [Int: [PlayedGame]] = [:]) {
        self.init(session: NextendoSession(showing: NextendoAccount(name: me.username, pid: String(me.key.nextendo ?? 0))), live: false)
        self.me = me
        self.list = list
        self.blocked = blocked
        self.played = played
        self.histories = histories
    }

    public func avatarURL(_ player: OnlinePlayer) -> URL { session.api.avatarURL(pid: player.key.nextendo ?? 0) }

    public func reload() async {
        guard live, session.signedIn, !loading else { return }
        loading = true
        defer { loading = false }
        await run {
            let api = self.session.api
            async let me = self.session.authorized { try await api.me(access: $0) }
            async let list = self.session.authorized { try await api.friends(access: $0) }
            async let blocked = self.session.authorized { try await api.blocked(access: $0) }
            async let played = self.session.authorized { try await api.history(of: nil, access: $0) }
            let read = try await (me, list, blocked, played)
            self.me = read.0
            self.list = read.1
            self.blocked = read.2
            self.played = read.3
        }
    }

    /// Sends a friend request to the owner of `code` (spaces and dashes as the player typed them). True when Nextendo took it.
    public func sendRequest(friendCode code: String) async -> Bool {
        let digits = code.filter { !$0.isWhitespace && $0 != "-" }
        guard !digits.isEmpty else { return false }
        return await change(sendingRequest: true) { try await self.session.api.sendRequest(friendCode: digits, access: $0) }
    }

    public func perform(_ action: NextendoFriendAction, on player: OnlinePlayer) async {
        guard let pid = player.key.nextendo else { return }
        await change { try await self.session.api.perform(action, pid: pid, access: $0) }
    }

    public func setFavorite(_ favorite: Bool, for player: OnlinePlayer) async {
        guard let pid = player.key.nextendo else { return }
        await change { try await self.session.api.setFavorite(favorite, pid: pid, access: $0) }
    }

    public func loadHistory(of player: OnlinePlayer) async {
        guard let pid = player.key.nextendo else { return }
        await run { self.histories[pid] = try await self.session.authorized { try await self.session.api.history(of: pid, access: $0) } }
    }

    @discardableResult
    private func change(sendingRequest: Bool = false, _ route: @escaping (String) async throws -> Void) async -> Bool {
        let done = await run(sendingRequest: sendingRequest) { try await self.session.authorized(route) }
        if done { await reload() }
        return done
    }

    @discardableResult
    private func run(sendingRequest: Bool = false, _ work: () async throws -> Void) async -> Bool {
        guard live else { return false }
        do {
            try await work()
            notice = nil
            return true
        } catch {
            notice = NextendoNotice(friendsError: error, sendingRequest: sendingRequest)
            return false
        }
    }

    private func clear() {
        me = nil
        list = FriendList()
        blocked = []
        played = []
        histories = [:]
        notice = nil
    }
}

extension NextendoNotice {
    /// What a friends route's failure means to the player: a friend request's own answers, a full list, a token without the
    /// friends scopes (a sign-in from before the friends features), or the session's notice.
    init(friendsError error: Error, sendingRequest: Bool) {
        switch error as? NextendoError {
        case .http(404, _) where sendingRequest: self = .unknownFriendCode
        case .http(400, _) where sendingRequest: self = .ownFriendCode
        case .http(409, _): self = .friendListFull
        case .http(403, _): self = .friendsScope
        case .http(let status, let code): self = .http(code.map { "\(status) \($0)" } ?? String(status))
        default: self.init(error)
        }
    }
}
