import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

/// Settings > Library > Online play > Friends: the player's profile and friend code, adding a friend, the requests, the friends with
/// what they play and their play history, the player's own recent games and the blocked players. Every change goes to Nextendo,
/// then the lists are read again (NextendoFriends).
package struct FriendsSheet: View {
    @ObservedObject private var friends: NextendoFriends
    @ObservedObject private var presence: NextendoPresenceFeed
    @EnvironmentObject private var loc: Localizer
    @State private var code = ""
    @State private var copied = false
    @State private var open: Int?
    @State private var asking: Question?
    private let close: () -> Void

    /// A removal or a block waits for a yes under the friend's row.
    struct Question: Equatable {
        var action: NextendoFriendAction
        var pid: Int
    }

    package init(friends: NextendoFriends = .shared, presence: NextendoPresenceFeed = .shared, close: @escaping () -> Void) {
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
        } leading: {
            if friends.loading {
                ProgressView().controlSize(.small)
            } else {
                Button(loc.t("nextendo.friends.reload")) { Task { await friends.reload() } }
                    .buttonStyle(DSTextButtonStyle())
                    .padTarget("friends.reload", scope: "main") { Task { await friends.reload() } }
            }
        } buttons: {
            DSSheetPrimaryButton(loc.t("nextendo.friends.done"), action: close)
        }
        .task { await friends.reload() }
    }

    // MARK: The player

    private var profile: some View {
        CardGroup("") {
            HStack(spacing: DS.Space.s) {
                FriendAvatar(url: friends.me.map(friends.avatarURL), name: friends.me?.displayName ?? "", color: friends.me?.color,
                             status: presence.visibility.status, size: 48)
                    .padding(.leading, DS.Space.m)
                PlayerRow(name: friends.me?.displayName ?? "", detail: friends.me.map { "\(loc.t("nextendo.friends.code")) \($0.friendCode)" } ?? "",
                          code: true) {
                    Button(copied ? loc.t("nextendo.friends.copied") : loc.t("nextendo.friends.copy"), action: copyCode)
                        .disabled(friends.me == nil)
                        .padTarget("friends.copy", scope: "main", activate: copyCode)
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
                .frame(width: 330)
                .padTarget("friends.status", scope: "main") { cycleVisibility() }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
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
        guard let code = friends.me?.friendCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
    }

    private var addFriend: some View {
        CardGroup(loc.t("nextendo.friends.add")) {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("nextendo.friends.addNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DS.Space.s) {
                    TextField("0000-0000-0000", text: $code).textFieldStyle(.roundedBorder).monospacedDigit().onSubmit(send)
                        .accessibilityLabel(loc.t("nextendo.friends.code"))
                    Button(loc.t("nextendo.friends.send"), action: send)
                        .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                        .padTarget("friends.send", scope: "main", activate: send)
                        .launcherRowControls()
                }
                if let notice = friends.notice {
                    DSRowMessageView(.warning(loc.nextendo(notice, server: friends.session.server.name)))
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func send() {
        Task { if await friends.sendRequest(friendCode: code) { code = "" } }
    }

    // MARK: Requests

    private var requests: some View {
        CardGroup(loc.t("nextendo.friends.requests")) {
            rows(friends.list.requests) { player in
                Button(loc.t("nextendo.friends.decline")) { act(.decline, player) }
                    .padTarget("friends.decline.\(player.pid)", scope: "main") { act(.decline, player) }
                Button(loc.t("nextendo.friends.accept")) { act(.accept, player) }
                    .padTarget("friends.accept.\(player.pid)", scope: "main") { act(.accept, player) }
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
            ForEach(Array(friends.list.sortedFriends.enumerated()), id: \.element.pid) { index, friend in
                if index > 0 { CardDivider() }
                Button { toggle(friend) } label: {
                    row(friend, detail: loc.presence(friend.presence), open: open == friend.pid) {
                        if friend.favorite { Image(systemName: "star.fill").foregroundStyle(DS.Color.symbolDefault) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padTarget("friends.friend.\(friend.pid)", scope: "main") { toggle(friend) }
                if open == friend.pid { details(friend) }
            }
        }
    }

    private func toggle(_ friend: NextendoPlayer) {
        asking = nil
        open = open == friend.pid ? nil : friend.pid
        if open != nil, friends.histories[friend.pid] == nil { Task { await friends.loadHistory(of: friend) } }
    }

    private func details(_ friend: NextendoPlayer) -> some View {
        CardDisclosureBody {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("nextendo.friends.history")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                let history = friends.histories[friend.pid] ?? []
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
                if let asking, asking.pid == friend.pid {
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
                        Button(loc.t("nextendo.friends.remove")) { asking = Question(action: .remove, pid: friend.pid) }
                        Button(loc.t("nextendo.friends.block")) { asking = Question(action: .block, pid: friend.pid) }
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
                    .padTarget("friends.unblock.\(player.pid)", scope: "main") { act(.unblock, player) }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    // MARK: Rows

    /// Rows with each player's friend code, or with `detail` instead.
    private func rows<Trailing: View>(_ players: [NextendoPlayer], detail: ((NextendoPlayer) -> String)? = nil,
                                      @ViewBuilder trailing: @escaping (NextendoPlayer) -> Trailing) -> some View {
        ForEach(Array(players.enumerated()), id: \.element.pid) { index, player in
            if index > 0 { CardDivider() }
            row(player, detail: detail?(player) ?? player.friendCode, code: detail == nil) { trailing(player) }
        }
    }

    private func row<Trailing: View>(_ player: NextendoPlayer, detail: String, code: Bool = false, open: Bool? = nil,
                                     @ViewBuilder trailing: @escaping () -> Trailing) -> some View {
        HStack(spacing: 0) {
            FriendAvatar(url: friends.avatarURL(player), name: player.displayName, color: player.color, status: player.presence.status)
                .padding(.leading, DS.Space.m)
            PlayerRow(name: player.displayName, detail: detail, code: code, open: open, trailing: trailing)
        }
    }

    private func act(_ action: NextendoFriendAction, _ player: NextendoPlayer) {
        asking = nil
        if action == .remove || action == .block { open = nil }
        Task { await friends.perform(action, on: player) }
    }
}
