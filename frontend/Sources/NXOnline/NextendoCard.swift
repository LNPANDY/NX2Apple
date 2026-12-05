import SwiftUI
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

/// Settings > Library > Online play: the Nextendo account, the games that play online, and the client ID for a player's own application.
package struct NextendoCard: View {
    @ObservedObject private var session = NextendoSession.shared
    @EnvironmentObject private var loc: Localizer
    @State private var enabled = NextendoSession.shared.games.enabled
    private let games: [OnlineGame]

    /// `games`: the library's, one row per title ID, by name.
    package init(games: [OnlineGame]) {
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
            CardDivider()
            CardRow(loc.t("nextendo.clientID"), detail: String(format: loc.t("nextendo.clientIDNote"), server)) {
                TextField(session.hasBakedClientID ? "" : "nxc_…", text: $session.clientIDOverride)
                    .textFieldStyle(.roundedBorder).frame(width: 180)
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

/// Play: a game with online play on starts once its Nextendo session is ready (NextendoSession.launchEnvironment).
@MainActor
package enum NextendoLaunch {
    package static func start(_ titleID: String, _ go: @escaping ([String: String]) -> Void) {
        guard NextendoSession.shared.games.isEnabled(titleID) else { go([:]); return }
        Task { @MainActor in go(await NextendoSession.shared.launchEnvironment(titleID: titleID)) }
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
        }
    }
}
