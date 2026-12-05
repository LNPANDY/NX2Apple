import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

/// Settings > Library > Online play > Friends: the player's profile and friend code, adding a friend, the requests, the friends with
/// what they play and their play history, the player's own recent games and the blocked players, of the fork's own network and of a
/// Nextendo server while signed in (OnlineFriends).
package struct FriendsSheet: View {
    @ObservedObject private var friends: OnlineFriends
    @ObservedObject private var presence: NextendoPresenceFeed
    @EnvironmentObject private var loc: Localizer
    @State private var code = ""
    @State private var copied = false
    @State private var nameDraft = ""
    @State private var renaming = false
    @State private var open: PlayerKey?
    @State private var asking: Question?
    @State private var forgetting = false
    private let close: () -> Void

    /// A removal or a block waits for a yes under the friend's row.
    struct Question: Equatable {
        var action: NextendoFriendAction
        var key: PlayerKey
    }

    package init(friends: OnlineFriends = .shared, presence: NextendoPresenceFeed = .shared, close: @escaping () -> Void) {
        self.friends = friends
        self.presence = presence
        self.close = close
    }

    package var body: some View {
        DSScrollingSheet(width: 640, height: 720, title: loc.t("nextendo.friends.title")) {
            profile
            addFriend
            if !friends.list.requests.isEmpty { requests }
            if !friends.list.sent.isEmpty { sent }
            friendList
            if !friends.played.isEmpty { recentlyPlayed }
            if !friends.blocked.isEmpty { blocked }
            identity
        } leading: {
            if friends.loading { ProgressView().controlSize(.small) }
        } buttons: {
            DSSheetPrimaryButton(loc.t("nextendo.friends.done"), action: close)
        }
        .task {   // the lists keep themselves current while the sheet is open: no button for it
            while !Task.isCancelled {
                await friends.reload()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    // MARK: The player

    private var profile: some View {
        CardGroup("") {
            HStack(spacing: DS.Space.s) {
                FriendAvatar(url: friends.me.flatMap(friends.avatarURL), name: friends.me?.displayName ?? "", color: friends.me?.color,
                             status: presence.visibility.status, size: 48)
                    .padding(.leading, DS.Space.m)
                if renaming {
                    HStack(spacing: DS.Space.s) {
                        TextField(friends.p2p.suggestedName, text: $nameDraft).textFieldStyle(.roundedBorder).onSubmit(saveName)
                            .onExitCommand { renaming = false }
                            .accessibilityLabel(loc.t("nextendo.friends.name"))
                        Button(loc.t("nextendo.friends.nameSave"), action: saveName)
                            .padTarget("friends.name", scope: "main", activate: saveName)
                            .launcherRowControls()
                    }
                    .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
                } else {
                    PlayerRow(name: friends.me?.displayName ?? "", detail: friends.me.map { "\(loc.t("nextendo.friends.code")) \($0.friendCode)" } ?? "",
                              code: true, rename: friends.p2p.needsName ? nil : { nameDraft = friends.p2p.name; renaming = true }) {
                        Button(copied ? loc.t("nextendo.friends.copied") : loc.t("nextendo.friends.copy"), action: copyCode)
                            .disabled(friends.me == nil)
                            .padTarget("friends.copy", scope: "main", activate: copyCode)
                    }
                }
            }
            if friends.p2p.needsName {
                CardDivider()
                nameRow
            }
            CardDivider()
            CardRow(loc.t("nextendo.friends.status"), detail: visibilityNote) {
                LauncherSegmented(options: [(NextendoPresenceFeed.Visibility.playing.rawValue, loc.t("nextendo.friends.status.playing")),
                                            (NextendoPresenceFeed.Visibility.online.rawValue, loc.t("nextendo.friends.status.online")),
                                            (NextendoPresenceFeed.Visibility.offline.rawValue, loc.t("nextendo.friends.status.offline"))],
                                  selection: presence.visibility.rawValue) { value in
                    presence.visibility = NextendoPresenceFeed.Visibility(rawValue: value) ?? .playing
                }
                .frame(width: 330)
                .padTarget("friends.status", scope: "main") { cycleVisibility() }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    /// The name friends on the fork's network see. The first time it is a made-up one, kept with one click.
    private var nameRow: some View {
        let p2p = friends.p2p
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = !draft.isEmpty && draft != p2p.name
        return CardRow(loc.t("nextendo.friends.name"), detail: p2p.needsName ? loc.t("nextendo.friends.nameNote") : "") {
            HStack(spacing: DS.Space.s) {
                TextField(p2p.suggestedName, text: $nameDraft).textFieldStyle(.roundedBorder).frame(width: 200).onSubmit(saveName)
                    .accessibilityLabel(loc.t("nextendo.friends.name"))
                if p2p.needsName || changed {
                    Button(changed ? loc.t("nextendo.friends.nameSave") : loc.t("nextendo.friends.nameKeep"), action: saveName)
                        .padTarget("friends.name", scope: "main", activate: saveName)
                        .launcherRowControls()
                }
            }
        }
        .onAppear { if nameDraft.isEmpty { nameDraft = p2p.name } }
    }

    private func saveName() {
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        friends.p2p.name = draft.isEmpty ? friends.p2p.suggestedName : draft
        nameDraft = friends.p2p.name
        renaming = false
    }

    private var visibilityNote: String {
        switch presence.visibility {
        case .playing: return loc.t("nextendo.friends.statusNote.playing")
        case .online: return loc.t("nextendo.friends.statusNote.online")
        case .offline: return loc.t("nextendo.friends.statusNote.offline")
        }
    }

    /// A controller's A on the status goes to the next choice.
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

    // MARK: Requests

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

    // MARK: Friends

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

    /// Joins a friend's room and starts its game, then gets out of the way.
    private func join(_ room: String) {
        Task {
            await OnlineLinks.join(room, friends: friends.p2p)
            if friends.p2p.room != nil { close() }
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
                        Spacer(minLength: DS.Space.s)
                        Button(loc.t("nextendo.friends.remove")) { asking = Question(action: .remove, key: friend.key) }
                        Button(loc.t("nextendo.friends.block")) { asking = Question(action: .block, key: friend.key) }
                    }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                }
            }
        }
    }

    // MARK: The player's games and blocks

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

    // MARK: This device's identity, out of the way at the bottom

    private var identity: some View {
        CardGroup(loc.t("nextendo.friends.identity")) {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("nextendo.friends.relayNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if forgetting {
                    DSRowMessageView(.warning(loc.t("nextendo.friends.forgetAsk")))
                    DSSheetConfirmButtons(cancelTitle: loc.t("nextendo.friends.cancel"), confirmTitle: loc.t("nextendo.friends.forget"),
                                          role: .destructive, scope: "friends.forget", cancel: { forgetting = false },
                                          confirm: { forgetting = false; Task { await friends.p2p.forget(); await friends.reload() } })
                } else {
                    HStack {
                        Spacer(minLength: DS.Space.s)
                        Button(loc.t("nextendo.friends.forget")) { forgetting = true }
                            .buttonStyle(LauncherSecondaryButtonStyle())
                    }
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
        }
    }

    // MARK: Rows

    /// Rows with each player's friend code, or with `detail` instead.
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
            FriendAvatar(url: friends.avatarURL(player), name: player.displayName, color: player.color, status: player.presence.status)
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
