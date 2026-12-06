import NextendoKit
import SwiftUI

struct NextendoAccountSection: View {
    @ObservedObject private var session = NextendoSession.shared
    @State private var showsFriends = false
    var friendsRow = true

    var body: some View {
        Section {
            LabeledContent {
                if session.busy {
                    ProgressView()
                } else if session.signedIn {
                    Button(ShellStrings.text("Sign out"), role: .destructive) { Task { await session.signOut() } }
                        .accessibilityIdentifier("shellSettings.nextendo.signOut")
                        .shellTarget("shs.nextendo.signOut") { Task { await session.signOut() } }
                } else {
                    Button(ShellStrings.text("Sign in")) { signIn() }
                        .accessibilityIdentifier("shellSettings.nextendo.signIn")
                        .shellTarget("shs.nextendo.signIn", action: signIn)
                }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ShellStrings.text("\(server) account"))
                        Text(accountDetail).font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "globe")
                }
                .labelStyle(SettingsRowLabelStyle())
            }
            if friendsRow {
                Button { showsFriends = true } label: {
                    Label(ShellStrings.text("Friends"), systemImage: "person.2").labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.nextendo.friends")
                .shellTarget("shs.nextendo.friends") { showsFriends = true }
                .sheet(isPresented: $showsFriends) { OnlineFriendsView() }
            }
        } header: {
            Text(ShellStrings.text("Online play"))
        } footer: {
            Text(session.notice.map { $0.text(server: server) } ?? ShellStrings.text("Plays games online through \(server), a community service with its own accounts. You sign in on \(server)'s own page, and the app never sees your password. The account needs a verified e-mail address and a linked Discord account."))
        }
    }

    private var accountDetail: String {
        if session.busy { return ShellStrings.text("Waiting for \(server)…") }
        guard let account = session.account else { return ShellStrings.text("Not signed in") }
        return account.name.isEmpty ? account.pid : account.name
    }

    private func signIn() { Task { await session.signIn(doneTitle: ShellStrings.text("Signed in to \(server). You can go back to the app.")) } }

    private var server: String { session.server.name }
}

struct FriendsToolbarLabel: View {
    @ObservedObject private var friends = OnlineFriends.shared

    var body: some View {
        let count = friends.list.requests.count
        Label(ShellStrings.text("Friends"), systemImage: "person.2")
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(count > 9 ? "9+" : String(count))
                        .font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                        .background(Color.red, in: Capsule())
                        .offset(x: 8, y: -6)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityValue(count > 0 ? String(count) : "")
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

struct NextendoGameSection: View {
    let titleID: String
    var name = ""
    let native: Bool
    var play: (() -> Void)?
    @State private var on = false

    var body: some View {
        let toggle = Toggle(isOn: Binding(get: { on }, set: { value in
            NextendoSession.shared.games.set(titleID, value)
            on = value
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(ShellStrings.text("Online play"))
                if let version = NextendoGames.tested[NextendoGames.key(titleID)] {
                    Text(ShellStrings.text("Tested online with version \(version)")).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(NativeCreamToggleStyle())
        .accessibilityIdentifier("set.nextendo.online")
        .shellTarget("set.nextendo.online") { on.toggle(); NextendoSession.shared.games.set(titleID, on) }
        .onAppear { on = NextendoSession.shared.games.isEnabled(titleID) }
        if native {
            Section { RoomControls(titleID: titleID, name: name, play: play) } header: { Text(ShellStrings.text("Play together")) } footer: { RoomFooter(titleID: titleID) }
            Section { toggle } header: { Text(verbatim: NextendoSession.shared.server.name) } footer: { Text(ShellStrings.text("A game plays online only when it is on here. Its other settings stay as they are.")) }
        } else {
            SettingsGroup(title: ShellStrings.text("Play together")) { RoomControls(titleID: titleID, name: name, play: play) }
            SettingsGroup(title: NextendoSession.shared.server.name) { toggle }
        }
    }
}

struct RoomFooter: View {
    let titleID: String
    @ObservedObject var p2p: P2PFriends = .shared

    var body: some View {
        if let room = p2p.room, room.titleID == titleID.uppercased(), room.hosting {
            Text(ShellStrings.text("Friends tap the link, or Join on your row in their friends list."))
        } else {
            Text(ShellStrings.text("Open a room and send the link: friends tap it to play with you."))
        }
    }
}

struct RoomControls: View {
    let titleID: String
    var name = ""
    var play: (() -> Void)?
    @ObservedObject var p2p: P2PFriends = .shared
    @State private var link = ""
    @State private var busy = false
    @State private var copied = false

    var body: some View {
        if let room = p2p.room, room.titleID == titleID.uppercased() {
            VStack(alignment: .leading, spacing: 10) {
                if room.members.isEmpty {
                    Text(ShellStrings.text("Waiting for friends to join…")).font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(room.members) { member in
                    HStack(spacing: 10) {
                        FriendPicture(player: p2p.player(for: member), friends: .shared, size: 28)
                        Text(member.name.isEmpty ? "…" : member.name).lineLimit(1)
                        if member.host {
                            Text(ShellStrings.text("Host")).font(.caption).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 1).overlay(Capsule().stroke(.secondary.opacity(0.5)))
                        }
                        Spacer()
                        if !member.connected {
                            Text(ShellStrings.text("Reconnecting…")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .opacity(member.connected ? 1 : 0.6)
                }
                if room.hosting {
                    Text(verbatim: room.code).font(.body.monospaced())
                    HStack {
                        if let url = URL(string: room.link) {
                            ShareLink(item: url) { Label(ShellStrings.text("Share link"), systemImage: "square.and.arrow.up") }
                                .buttonStyle(.borderedProminent).accessibilityIdentifier("room.share")
                        }
                        Button(copied ? ShellStrings.text("Copied") : ShellStrings.text("Copy link")) { copy(room) }
                            .buttonStyle(.bordered).accessibilityIdentifier("room.copy")
                    }
                }
                HStack {
                    if let play {
                        Button(ShellStrings.text("Play"), action: play).buttonStyle(.bordered).accessibilityIdentifier("room.play")
                    }
                    Spacer()
                    Button(room.hosting ? ShellStrings.text("Close room") : ShellStrings.text("Leave room"), role: .destructive) { p2p.leaveRoom() }
                        .buttonStyle(.bordered).accessibilityIdentifier("room.leave")
                }
            }
        } else if p2p.phase == .needsSetup {
            Text(ShellStrings.text("Create your player in Friends first, then open a room here.")).font(.footnote).foregroundStyle(.secondary)
        } else {
            Button(ShellStrings.text("Open a room"), action: open).disabled(busy).accessibilityIdentifier("room.open")
                .task { await p2p.open() }
            HStack {
                TextField(ShellStrings.text("Paste a room link or code"), text: $link).onSubmit(join).accessibilityIdentifier("room.link")
                Button(ShellStrings.text("Join and play"), action: join).disabled(busy || link.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("room.join")
            }
            if let notice = p2p.notice {
                Text(notice.text(server: NextendoSession.shared.server.name)).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func open() {
        busy = true
        Task {
            _ = await p2p.hostRoom(titleID: titleID, game: name)
            busy = false
        }
    }

    private func join() {
        busy = true
        Task {
            if await p2p.joinRoom(link, titleID: titleID) {
                link = ""
                play?()
            }
            busy = false
        }
    }

    private func copy(_ room: OnlineRoom) {
        #if os(iOS)
        UIPasteboard.general.string = room.link
        #endif
        copied = true
    }
}

extension NextendoNotice {
    func text(server: String) -> String {
        switch self {
        case .noClientID: return ShellStrings.text("This build has no \(server) client ID. Name one as client_id in online-server.json.")
        case .signedOut: return ShellStrings.text("Sign in to \(server) to play online.")
        case .cancelled: return ShellStrings.text("Sign-in cancelled.")
        case .listener: return ShellStrings.text("The app could not receive the sign-in on this Mac or device. Try again.")
        case .expired: return ShellStrings.text("The sign-in has expired. Sign in again.")
        case .scope: return ShellStrings.text("\(server) refused the game token. Sign in again.")
        case .network: return ShellStrings.text("\(server) cannot be reached. Check the connection.")
        case .http(let what): return ShellStrings.text("\(server) answered with an error (\(what)).")
        case .refused(let what): return ShellStrings.text("\(server) refused the sign-in (\(what)).")
        case .serverFile: return ShellStrings.text("online-server.json does not read, so the app uses \(server).")
        case .notAllowed(.unverified): return ShellStrings.text("\(server) needs a verified e-mail address for online play.")
        case .notAllowed(.discordUnlinked): return ShellStrings.text("\(server) needs a linked Discord account for online play.")
        case .notAllowed(.suspended): return ShellStrings.text("This \(server) account is suspended.")
        case .notAllowed(.disabled): return ShellStrings.text("Online play is turned off for this \(server) account.")
        case .notAllowed(.elsewhere): return ShellStrings.text("This \(server) account is playing online somewhere else.")
        case .notAllowed(.unknown): return ShellStrings.text("\(server) does not allow online play for this account right now.")
        case .unknownFriendCode: return ShellStrings.text("No player has this friend code.")
        case .ownFriendCode: return ShellStrings.text("This is your own friend code.")
        case .friendListFull: return ShellStrings.text("A friend list is full: 300 friends at most.")
        case .friendsScope: return ShellStrings.text("Sign out and sign in again to let the app see your friends.")
        case .notAnInvite: return ShellStrings.text("This is not an invite link. Ask your friend for theirs, or sign in to \(server) to add them by friend code.")
        case .unreachable: return ShellStrings.text("Other players cannot be reached right now. Check the connection.")
        case .noRoom: return ShellStrings.text("No room with this link is open right now. Ask the host for a new one.")
        case .roomClosed: return ShellStrings.text("The host closed the room.")
        case .friends(let reason): return reason
        }
    }
}
