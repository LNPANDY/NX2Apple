import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

/// A game of the library, as the online card lists it.
package struct OnlineGame: Equatable {
    package var titleID: String
    package var name: String

    package init(titleID: String, name: String) {
        self.titleID = titleID
        self.name = name
    }
}

/// Settings > Library > Online play: the friends, the Nextendo account and the games that play online on its server. Another server, or a client
/// ID of a player's own, is online-server.json's (NextendoServer).
package struct NextendoCard: View {
    @ObservedObject private var session: NextendoSession
    @ObservedObject private var friends: OnlineFriends
    @ObservedObject private var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var enabled: Set<String>
    @State private var showsFriends = false
    @State private var showsRoom = false
    private let games: [OnlineGame]

    /// `games`: the library's, one row per title ID, by name.
    package init(games: [OnlineGame], session: NextendoSession = .shared, friends: OnlineFriends = .shared) {
        self.session = session
        self.friends = friends
        self.p2p = friends.p2p
        _enabled = State(initialValue: session.games.enabled)
        var seen = Set<String>()
        self.games = games.filter { seen.insert(NextendoGames.key($0.titleID)).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package var body: some View {
        CardGroup(loc.t("nextendo.title"), footnote: String(format: loc.t("nextendo.note"), server, server)) {
            CardRow(loc.t("nextendo.rooms.title"), detail: roomDetail) {
                Button(loc.t("nextendo.friends.open")) { showsRoom = true }
                    .padTarget("nextendo.rooms", scope: "main") { showsRoom = true }
            }
            CardDivider()
            CardRow(loc.t("nextendo.friends.title"), detail: friendsDetail) {
                Button(loc.t("nextendo.friends.open")) { showsFriends = true }
                    .padTarget("nextendo.friends", scope: "main") { showsFriends = true }
            }
            CardDivider()
            CardRow(String(format: loc.t("nextendo.account"), server), detail: accountDetail, message: session.notice.map { .warning(loc.nextendo($0, server: server)) }) {
                if session.busy {
                    ProgressView().controlSize(.small)
                } else if session.signedIn {
                    Button(loc.t("nextendo.signOut")) { Task { await session.signOut() } }
                        .padTarget("nextendo.signOut", scope: "main") { Task { await session.signOut() } }
                } else {
                    Button(loc.t("nextendo.signIn")) { signIn() }
                        .padTarget("nextendo.signIn", scope: "main") { signIn() }
                }
            }
            CardDivider()
            if games.isEmpty {
                CardRow(loc.t("nextendo.games"), detail: loc.t("nextendo.noGames")) { EmptyView() }
            }
            ForEach(Array(games.enumerated()), id: \.element.titleID) { index, game in
                if index > 0 { CardDivider() }
                let key = NextendoGames.key(game.titleID)
                CardRow(game.name, detail: NextendoGames.tested[key].map { String(format: loc.t("nextendo.tested"), $0) } ?? "") {
                    Toggle(game.name, isOn: binding(key)).labelsHidden().toggleStyle(LauncherSwitchStyle())
                        .padTarget("nextendo.game." + key, scope: "main") { binding(key).wrappedValue.toggle() }
                }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
        .sheet(isPresented: $showsFriends) { FriendsSheet(friends: friends) { showsFriends = false } }
        .sheet(isPresented: $showsRoom) { RoomSheet(games: games, p2p: p2p) { showsRoom = false } }
    }

    private var roomDetail: String {
        guard let room = p2p.room else { return loc.t("nextendo.rooms.summary") }
        let game = games.first { $0.titleID.uppercased() == room.titleID }?.name ?? room.titleID
        return String(format: loc.t(room.hosting ? "nextendo.rooms.hostingDetail" : "nextendo.rooms.joinedDetail"), game)
    }

    private var friendsDetail: String {
        let online = friends.list.friends.filter { $0.presence.status != .offline }.count
        return friends.list.friends.isEmpty ? "" : String(format: loc.t("nextendo.friends.summary"), String(online))
    }

    private var accountDetail: String {
        if session.busy { return String(format: loc.t("nextendo.working"), server) }
        guard let account = session.account else { return loc.t("nextendo.notSignedIn") }
        return account.name.isEmpty ? account.pid : account.name
    }

    private func signIn() { Task { await session.signIn(doneTitle: String(format: loc.t("nextendo.doneTitle"), server)) } }

    private var server: String { session.server.name }

    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { enabled.contains(key) }, set: { on in
            session.games.set(key, on)
            enabled = session.games.enabled
        })
    }
}

/// Play: a game with online play on starts once its Nextendo session is ready (NextendoSession.launchEnvironment). Once the game
/// runs, the player's friends may see it (NextendoPresenceFeed).
@MainActor
package enum NextendoLaunch {
    package static func start(_ titleID: String, _ go: @escaping ([String: String]) -> Void) {
        let session = NextendoSession.shared
        if let room = P2PFriends.shared.roomEnvironment(titleID: titleID) {
            go(room)
            share(titleID)
            return
        }
        guard session.games.isEnabled(titleID) else {
            go([:])
            share(titleID)
            return
        }
        Task { @MainActor in
            go(await session.launchEnvironment(titleID: titleID))
            share(titleID)
        }
    }

    private static func share(_ titleID: String) {
        NextendoPresenceFeed.shared.playing(titleID) { running(titleID) }
    }

    /// A build of the game runs on this Mac: one of the running apps has it as DMTitleID in its Info.plist.
    static func running(_ titleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard let info = app.bundleURL.flatMap({ NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) }) else { return false }
            return (info["DMTitleID"] as? String)?.uppercased() == titleID.uppercased()
        }
    }
}

extension Localizer {
    /// What a notice of `server`'s session says, in the launcher's language.
    func nextendo(_ notice: NextendoNotice, server: String) -> String {
        switch notice {
        case .noClientID: return String(format: t("nextendo.error.noClientID"), server)
        case .signedOut: return String(format: t("nextendo.error.signedOut"), server)
        case .cancelled: return t("nextendo.error.cancelled")
        case .listener: return t("nextendo.error.listener")
        case .expired: return t("nextendo.error.expired")
        case .scope: return String(format: t("nextendo.error.scope"), server)
        case .network: return String(format: t("nextendo.error.network"), server)
        case .http(let what): return String(format: t("nextendo.error.http"), server, what)
        case .refused(let why): return String(format: t("nextendo.error.refused"), server, why)
        case .serverFile: return String(format: t("nextendo.error.serverFile"), server)
        case .notAllowed(.unverified): return String(format: t("nextendo.reason.unverified"), server)
        case .notAllowed(.discordUnlinked): return String(format: t("nextendo.reason.discordUnlinked"), server)
        case .notAllowed(.suspended): return String(format: t("nextendo.reason.suspended"), server)
        case .notAllowed(.disabled): return String(format: t("nextendo.reason.disabled"), server)
        case .notAllowed(.elsewhere): return String(format: t("nextendo.reason.elsewhere"), server)
        case .notAllowed(.unknown): return String(format: t("nextendo.reason.unknown"), server)
        case .unknownFriendCode: return t("nextendo.friends.error.unknownCode")
        case .ownFriendCode: return t("nextendo.friends.error.ownCode")
        case .friendListFull: return t("nextendo.friends.error.full")
        case .friendsScope: return t("nextendo.friends.error.scope")
        case .notAnInvite: return String(format: t("nextendo.friends.error.notAnInvite"), server)
        case .unreachable: return t("nextendo.error.unreachable")
        case .noRoom: return t("nextendo.error.noRoom")
        }
    }
}
