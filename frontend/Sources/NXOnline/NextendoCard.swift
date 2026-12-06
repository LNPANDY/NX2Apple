import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

package struct OnlineGame: Equatable {
    package var titleID: String
    package var name: String

    package init(titleID: String, name: String) {
        self.titleID = titleID
        self.name = name
    }
}

package struct NextendoCard: View {
    @ObservedObject private var session: NextendoSession
    @ObservedObject private var friends: OnlineFriends
    @EnvironmentObject private var loc: Localizer
    @State private var enabled: Set<String>
    private let games: [OnlineGame]

    package init(games: [OnlineGame], session: NextendoSession = .shared, friends: OnlineFriends = .shared) {
        self.session = session
        self.friends = friends
        _enabled = State(initialValue: session.games.enabled)
        var seen = Set<String>()
        self.games = games.filter { seen.insert(NextendoGames.key($0.titleID)).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package var body: some View {
        CardGroup(loc.t("nextendo.title"), footnote: String(format: loc.t("nextendo.note"), server, server)) {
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

extension Notification.Name {
    package static let openFriendsTab = Notification.Name("io.github.lumysia.nx2apple-online.openFriendsTab")
}

package struct OnlineSettingsPointer: View {
    @ObservedObject private var friends: OnlineFriends
    @EnvironmentObject private var loc: Localizer

    package init(friends: OnlineFriends = .shared) { self.friends = friends }

    package var body: some View {
        CardGroup(loc.t("nextendo.title")) {
            CardRow(loc.t("friends.moved"), detail: friendsDetail) {
                Button(loc.t("friends.openTab"), action: open)
                    .padTarget("nextendo.friends", scope: "main", activate: open)
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func open() { NotificationCenter.default.post(name: .openFriendsTab, object: nil) }

    private var friendsDetail: String {
        let online = friends.list.friends.filter { $0.presence.status != .offline }.count
        return friends.list.friends.isEmpty ? "" : String(format: loc.t("nextendo.friends.summary"), String(online))
    }
}

package struct FriendsTabBadge: View {
    @ObservedObject private var friends: OnlineFriends

    package init(friends: OnlineFriends = .shared) { self.friends = friends }

    package var body: some View {
        let count = friends.list.requests.count
        Group {
            if count > 0 {
                Text(count > 9 ? "9+" : String(count))
                    .font(.system(size: 10, weight: .bold)).monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).frame(minWidth: 16, minHeight: 16)
                    .background(Color.red, in: Capsule())
                    .accessibilityLabel(String(count))
            }
        }
        .task {
            guard NSClassFromString("XCTestCase") == nil else { return }
            await friends.p2p.open()
            while !Task.isCancelled {
                if friends.nextendo.session.signedIn { await friends.nextendo.reload() }
                try? await Task.sleep(nanoseconds: 180_000_000_000)
            }
        }
    }
}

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

    static func running(_ titleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard let info = app.bundleURL.flatMap({ NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) }) else { return false }
            return (info["DMTitleID"] as? String)?.uppercased() == titleID.uppercased()
        }
    }
}

extension Localizer {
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
        case .roomClosed: return t("nextendo.error.roomClosed")
        case .friends(let reason): return reason
        }
    }
}
