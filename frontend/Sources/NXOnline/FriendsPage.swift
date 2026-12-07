import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

package struct FriendsPage: View {
    @ObservedObject private var friends: OnlineFriends
    @ObservedObject private var presence: NextendoPresenceFeed
    @ObservedObject private var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var code = ""
    @State private var copied = false
    @State private var nameDraft = ""
    @State private var renaming = false
    @State private var open: PlayerKey?
    @State private var asking: Question?
    @State private var choosingAvatar = false
    private let games: [OnlineGame]
    private let session: NextendoSession

    struct Question: Equatable {
        var action: NextendoFriendAction
        var key: PlayerKey
    }

    package init(games: [OnlineGame], friends: OnlineFriends = .shared, presence: NextendoPresenceFeed = .shared, session: NextendoSession = .shared) {
        self.friends = friends
        self.presence = presence
        p2p = friends.p2p
        self.games = games
        self.session = session
    }

    package var body: some View {
        LauncherPageScroll(memoryKey: "friends", header: { EmptyView() }) {
            HStack(alignment: .firstTextBaseline) {
                CardPageHeading(loc.t("nextendo.friends.title"), note: loc.t("friends.note"))
                Spacer(minLength: DS.Space.s)
                if friends.loading { ProgressView().controlSize(.small) }
            }
            if p2p.ready {
                if let phrase = p2p.recoveryPhrase { RecoveryPhraseCard(p2p: p2p, phrase: phrase) }
                profile
                addFriend
                if !friends.list.requests.isEmpty { requests }
                if !friends.list.sent.isEmpty { sent }
                friendList
                if !friends.played.isEmpty { recentlyPlayed }
                if !friends.blocked.isEmpty { blocked }
                NextendoCard(games: games, session: session, friends: friends)
                ThisDeviceCard(p2p: p2p)
            } else {
                PlayerSetupCard(p2p: p2p)
                NextendoCard(games: games, session: session, friends: friends)
            }
        }
        .task {
            while !Task.isCancelled {
                await friends.reload()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    private var profile: some View {
        CardGroup("") {
            HStack(spacing: DS.Space.s) {
                Button { choosingAvatar.toggle() } label: {
                    FriendAvatar(url: friends.me.flatMap(friends.avatarURL), name: friends.me?.displayName ?? "", color: friends.me?.color,
                                 emoji: friends.me?.avatarEmoji, status: presence.visibility.status, size: 48)
                        .overlay(alignment: .bottomLeading) {
                            Image(systemName: "pencil.circle.fill").font(.system(size: 15)).symbolRenderingMode(.palette)
                                .foregroundStyle(DS.Color.textPrimary, DS.Color.surface)
                        }
                }
                .buttonStyle(.plain).launcherHover()
                .help(loc.t("friends.avatar.change")).accessibilityLabel(loc.t("friends.avatar.change"))
                .padTarget("friends.avatar", scope: "main") { choosingAvatar.toggle() }
                .popover(isPresented: $choosingAvatar, arrowEdge: .bottom) {
                    AvatarChooser(p2p: friends.p2p) { choosingAvatar = false }.environmentObject(loc)
                }
                .padding(.leading, DS.Space.m)
                if renaming {
                    HStack(spacing: DS.Space.s) {
                        TextField(p2p.name, text: $nameDraft).textFieldStyle(.roundedBorder).onSubmit(saveName)
                            .onExitCommand { renaming = false }
                            .accessibilityLabel(loc.t("nextendo.friends.name"))
                        Button(loc.t("nextendo.friends.nameSave"), action: saveName)
                            .padTarget("friends.name", scope: "main", activate: saveName)
                            .launcherRowControls()
                    }
                    .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
                } else {
                    PlayerRow(name: friends.me?.displayName ?? "", detail: friends.me.map { "\(loc.t("nextendo.friends.code")) \($0.friendCode)" } ?? "",
                              code: true, rename: { nameDraft = p2p.name; renaming = true }) {
                        Button(copied ? loc.t("nextendo.friends.copied") : loc.t("nextendo.friends.copy"), action: copyCode)
                            .disabled(friends.me == nil)
                            .padTarget("friends.copy", scope: "main", activate: copyCode)
                    }
                }
            }
            CardDivider()
            CardRow(loc.t("nextendo.friends.status"), detail: visibilityNote) {
                LauncherSegmented(options: [(NextendoPresenceFeed.Visibility.playing.rawValue, loc.t("nextendo.friends.status.playing")),
                                            (NextendoPresenceFeed.Visibility.online.rawValue, loc.t("nextendo.friends.status.online")),
                                            (NextendoPresenceFeed.Visibility.offline.rawValue, loc.t("nextendo.friends.status.offline"))],
                                  selection: presence.visibility.rawValue) { value in
                    presence.visibility = NextendoPresenceFeed.Visibility(rawValue: value) ?? .playing
                }
                .frame(width: 360)
                .padTarget("friends.status", scope: "main") { cycleVisibility() }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func saveName() {
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renaming = false
        guard !draft.isEmpty, draft != p2p.name else { return }
        Task { await p2p.setName(draft) }
    }

    private var visibilityNote: String {
        switch presence.visibility {
        case .playing: return loc.t("nextendo.friends.statusNote.playing")
        case .online: return loc.t("nextendo.friends.statusNote.online")
        case .offline: return loc.t("nextendo.friends.statusNote.offline")
        }
    }

    private func cycleVisibility() {
        let all = NextendoPresenceFeed.Visibility.allCases
        presence.visibility = all[((all.firstIndex(of: presence.visibility) ?? 0) + 1) % all.count]
    }

    private func copyCode() {
        guard !friends.invite.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(friends.invite, forType: .string)
        copied = true
    }

    private var addFriend: some View {
        CardGroup(loc.t("nextendo.friends.add")) {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(String(format: loc.t("nextendo.friends.addNote"), friends.serverName)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DS.Space.s) {
                    TextField("nx2a-online://friend/…", text: $code).textFieldStyle(.roundedBorder).onSubmit(send)
                        .accessibilityLabel(loc.t("nextendo.friends.code"))
                    Button(loc.t("nextendo.friends.send"), action: send)
                        .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                        .padTarget("friends.send", scope: "main", activate: send)
                        .launcherRowControls()
                }
                if let notice = friends.notice {
                    DSRowMessageView(.warning(loc.nextendo(notice, server: friends.serverName)))
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func send() {
        Task { if await friends.sendRequest(code) { code = "" } }
    }

    private var requests: some View {
        CardGroup(loc.t("nextendo.friends.requests")) {
            rows(friends.list.requests) { player in
                Button(loc.t("nextendo.friends.decline")) { act(.decline, player) }
                    .padTarget("friends.decline.\(player.key.tag)", scope: "main") { act(.decline, player) }
                Button(loc.t("nextendo.friends.accept")) { act(.accept, player) }
                    .padTarget("friends.accept.\(player.key.tag)", scope: "main") { act(.accept, player) }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private var sent: some View {
        CardGroup(loc.t("nextendo.friends.sent")) {
            rows(friends.list.sent, detail: { _ in loc.t("nextendo.friends.waiting") }) { _ in EmptyView() }
        }
    }

    private var friendList: some View {
        CardGroup(loc.t("nextendo.friends.list"), footnote: friends.list.friends.isEmpty ? loc.t("nextendo.friends.none") : "") {
            ForEach(Array(friends.list.sortedFriends.enumerated()), id: \.element.key) { index, friend in
                if index > 0 { CardDivider() }
                Button { toggle(friend) } label: {
                    row(friend, detail: loc.presence(friend.presence), open: open == friend.key) {
                        if let room = friend.presence.room, friends.p2p.room?.link != room {
                            Button(loc.t("nextendo.rooms.friendJoin")) { join(room) }
                                .buttonStyle(LauncherSecondaryButtonStyle())
                                .padTarget("friends.join.\(friend.key.tag)", scope: "main") { join(room) }
                        }
                        if friend.favorite { Image(systemName: "star.fill").foregroundStyle(DS.Color.symbolDefault) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padTarget("friends.friend.\(friend.key.tag)", scope: "main") { toggle(friend) }
                if open == friend.key { details(friend) }
            }
        }
    }

    private func join(_ room: String) {
        Task {
            await OnlineLinks.join(room, friends: friends.p2p)
        }
    }

    private func toggle(_ friend: OnlinePlayer) {
        asking = nil
        open = open == friend.key ? nil : friend.key
        if open != nil, friends.histories[friend.key] == nil { Task { await friends.loadHistory(of: friend) } }
    }

    private func details(_ friend: OnlinePlayer) -> some View {
        CardDisclosureBody {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("nextendo.friends.history")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                let history = friends.histories[friend.key] ?? []
                if history.isEmpty {
                    Text(loc.t("nextendo.friends.noHistory")).font(DS.Font.callout).foregroundStyle(DS.Color.textTertiary)
                }
                ForEach(history.prefix(5)) { game in
                    HStack {
                        Text(game.name).font(DS.Font.body)
                        Spacer(minLength: DS.Space.s)
                        Text(loc.played(game)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    }
                }
                if let asking, asking.key == friend.key {
                    let blocking = asking.action == .block
                    DSRowMessageView(.warning(String(format: blocking ? loc.t("nextendo.friends.blockAsk") : loc.t("nextendo.friends.removeAsk"),
                                                     friend.displayName)))
                    DSSheetConfirmButtons(cancelTitle: loc.t("nextendo.friends.cancel"),
                                          confirmTitle: blocking ? loc.t("nextendo.friends.block") : loc.t("nextendo.friends.remove"),
                                          role: .destructive, scope: "friends.confirm", cancel: { self.asking = nil },
                                          confirm: { act(asking.action, friend) })
                } else {
                    HStack(spacing: DS.Space.s) {
                        Button(friend.favorite ? loc.t("nextendo.friends.unfavorite") : loc.t("nextendo.friends.favorite")) {
                            Task { await friends.setFavorite(!friend.favorite, for: friend) }
                        }
                        if friend.key.p2p != nil {
                            Button(friend.muted ? loc.t("friends.unmute") : loc.t("friends.mute")) {
                                Task { await p2p.setMuted(!friend.muted, for: friend) }
                            }
                        }
                        Spacer(minLength: DS.Space.s)
                        Button(loc.t("nextendo.friends.remove")) { asking = Question(action: .remove, key: friend.key) }
                        Button(loc.t("nextendo.friends.block")) { asking = Question(action: .block, key: friend.key) }
                    }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                }
            }
        }
    }

    private var recentlyPlayed: some View {
        CardGroup(loc.t("nextendo.friends.myHistory")) {
            ForEach(Array(friends.played.prefix(5).enumerated()), id: \.element.id) { index, game in
                if index > 0 { CardDivider() }
                CardRow(game.name, detail: loc.played(game)) { EmptyView() }
            }
        }
    }

    private var blocked: some View {
        CardGroup(loc.t("nextendo.friends.blocked")) {
            rows(friends.blocked) { player in
                Button(loc.t("nextendo.friends.unblock")) { act(.unblock, player) }
                    .padTarget("friends.unblock.\(player.key.tag)", scope: "main") { act(.unblock, player) }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func rows<Trailing: View>(_ players: [OnlinePlayer], detail: ((OnlinePlayer) -> String)? = nil,
                                      @ViewBuilder trailing: @escaping (OnlinePlayer) -> Trailing) -> some View {
        ForEach(Array(players.enumerated()), id: \.element.key) { index, player in
            if index > 0 { CardDivider() }
            row(player, detail: detail?(player) ?? player.friendCode, code: detail == nil) { trailing(player) }
        }
    }

    private func row<Trailing: View>(_ player: OnlinePlayer, detail: String, code: Bool = false, open: Bool? = nil,
                                     @ViewBuilder trailing: @escaping () -> Trailing) -> some View {
        HStack(spacing: 0) {
            FriendAvatar(player, friends: friends, status: player.presence.status)
                .padding(.leading, DS.Space.m)
            PlayerRow(name: player.displayName, detail: detail, code: code, open: open, trailing: trailing)
        }
    }

    private func act(_ action: NextendoFriendAction, _ player: OnlinePlayer) {
        asking = nil
        if action == .remove || action == .block { open = nil }
        Task { await friends.perform(action, on: player) }
    }
}
