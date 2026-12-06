import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel
import NextendoKit

package struct PlayTogether<Label: View>: View {
    @ObservedObject private var p2p: P2PFriends
    @State private var open = false
    private let titleID: String
    private let name: String
    private let play: () -> Void
    private let label: (@escaping () -> Void) -> Label

    package init(titleID: String, name: String, p2p: P2PFriends = .shared, play: @escaping () -> Void,
                 @ViewBuilder label: @escaping (@escaping () -> Void) -> Label) {
        self.titleID = titleID
        self.name = name
        self.p2p = p2p
        self.play = play
        self.label = label
    }

    package var body: some View {
        label { open = true }
            .popover(isPresented: $open, arrowEdge: .bottom) {
                PlayTogetherPanel(titleID: titleID, name: name, p2p: p2p, play: play)
            }
    }
}

package struct PlayTogetherPanel: View {
    @ObservedObject var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var link = ""
    @State private var busy = false
    @State private var copied = false
    let titleID: String
    let name: String
    let play: () -> Void

    package init(titleID: String, name: String, p2p: P2PFriends = .shared, play: @escaping () -> Void) {
        self.titleID = titleID
        self.name = name
        self.p2p = p2p
        self.play = play
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            Text(loc.t("nextendo.rooms.title")).font(DS.Font.headline)
            if let room = p2p.room, room.titleID == titleID.uppercased() {
                current(room)
            } else if p2p.phase == .needsSetup {
                Text(loc.t("rooms.needsPlayer")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(loc.t("friends.openTab")) { NotificationCenter.default.post(name: .openFriendsTab, object: nil) }
                    .padTarget("rooms.friends", scope: "main") { NotificationCenter.default.post(name: .openFriendsTab, object: nil) }
            } else {
                start
            }
            if let notice = p2p.notice, notice == .noRoom || notice == .unreachable || notice == .roomClosed {
                DSRowMessageView(.warning(loc.nextendo(notice, server: "")))
            }
        }
        .padding(DS.Space.l)
        .frame(width: 360)
        .task { await p2p.open() }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            Text(String(format: loc.t("nextendo.rooms.hostNote"), name)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: host) { LauncherHeroActionLabel(title: loc.t("nextendo.rooms.open"), symbol: "person.2.fill", loading: busy) }
                .buttonStyle(LauncherActionButtonStyle())
                .disabled(busy)
                .padTarget("rooms.open", scope: "main", activate: host)
            Divider().padding(.vertical, DS.Space.xs)
            Text(loc.t("nextendo.rooms.joinNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DS.Space.s) {
                TextField("nx2a-online://room/…", text: $link).textFieldStyle(.roundedBorder).onSubmit(join)
                    .accessibilityLabel(loc.t("nextendo.rooms.join"))
                Button(loc.t("nextendo.rooms.joinButton"), action: join)
                    .disabled(busy || link.trimmingCharacters(in: .whitespaces).isEmpty)
                    .padTarget("rooms.join", scope: "main", activate: join)
            }
        }
    }

    private func current(_ room: OnlineRoom) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            Text(room.hosting ? loc.t("nextendo.rooms.hostingNote") : loc.t("nextendo.rooms.joinedNote"))
                .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
            members(room)
            if room.hosting {
                HStack(spacing: DS.Space.s) {
                    Text(room.code).font(DS.Font.body.monospaced()).textSelection(.enabled)
                    Spacer(minLength: DS.Space.s)
                    Button(copied ? loc.t("nextendo.friends.copied") : loc.t("nextendo.rooms.copy")) { copy(room) }
                        .padTarget("rooms.copy", scope: "main") { copy(room) }
                }
            }
            HStack(spacing: DS.Space.s) {
                Button(action: play) { LauncherHeroActionLabel(title: loc.t("nextendo.rooms.play"), symbol: "play.fill") }
                    .buttonStyle(LauncherActionButtonStyle())
                    .padTarget("rooms.play", scope: "main", activate: play)
                Spacer(minLength: DS.Space.s)
                Button(room.hosting ? loc.t("nextendo.rooms.close") : loc.t("nextendo.rooms.leave")) { p2p.leaveRoom() }
                    .padTarget("rooms.leave", scope: "main") { p2p.leaveRoom() }
            }
        }
    }

    private func members(_ room: OnlineRoom) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            if room.members.isEmpty {
                Text(loc.t("nextendo.rooms.waiting")).font(DS.Font.callout).foregroundStyle(DS.Color.textTertiary)
            }
            ForEach(room.members) { member in
                HStack(spacing: DS.Space.s) {
                    let known = p2p.list.friends.first { $0.key.p2p == member.id } ?? (p2p.me?.key.p2p == member.id ? p2p.me : nil)
                    FriendAvatar(url: p2p.picture(of: known?.avatar), name: member.name, color: AvatarAnimals.color(forKey: member.id),
                                 emoji: known?.avatarEmoji ?? AvatarAnimals.emoji(AvatarAnimals.animal(forKey: member.id)),
                                 status: member.connected ? .online : .offline, size: 28)
                    Text(member.name.isEmpty ? "…" : member.name).font(DS.Font.body).foregroundStyle(DS.Color.textPrimary).lineLimit(1)
                    if member.host {
                        Text(loc.t("nextendo.rooms.hostBadge")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                            .padding(.horizontal, DS.Space.xs).padding(.vertical, 1)
                            .overlay(Capsule().stroke(DS.Color.textTertiary, lineWidth: 1))
                    }
                    Spacer(minLength: DS.Space.s)
                    if !member.connected {
                        Text(loc.t("nextendo.rooms.reconnecting")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    }
                }
                .opacity(member.connected ? 1 : 0.6)
            }
        }
    }

    private func host() {
        busy = true
        Task {
            if await p2p.hostRoom(titleID: titleID, game: name), let room = p2p.room {
                copy(room)
                play()
            }
            busy = false
        }
    }

    private func join() {
        busy = true
        Task {
            if await p2p.joinRoom(link, titleID: titleID) {
                link = ""
                play()
            }
            busy = false
        }
    }

    private func copy(_ room: OnlineRoom) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(room.link, forType: .string)
        copied = true
    }
}

package enum OnlineLinkHandler {
    @MainActor package static func open(_ urls: [URL]) {
        for url in urls { OnlineLinks.open(url) }
    }

    @MainActor package static func play(_ start: @escaping (String) -> Void) {
        OnlineLinks.play = start
    }
}
