import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NextendoKit

/// Settings > Library > Online play > Play together: a room on the fork's own network. Open one for a game and send the link, or paste
/// a friend's link. Then the game starts as usual and its local wireless plays with everyone in the room.
package struct RoomSheet: View {
    @ObservedObject private var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var game: String
    @State private var link = ""
    @State private var busy = false
    @State private var copied = false
    private let games: [OnlineGame]
    private let close: () -> Void

    package init(games: [OnlineGame], p2p: P2PFriends = .shared, close: @escaping () -> Void) {
        self.games = games
        self.p2p = p2p
        self.close = close
        _game = State(initialValue: p2p.room?.titleID ?? games.first?.titleID ?? "")
    }

    package var body: some View {
        DSScrollingSheet(width: 600, height: 520, title: loc.t("nextendo.rooms.title")) {
            if let room = p2p.room {
                current(room)
            } else {
                host
                join
            }
        } leading: {
            if busy { ProgressView().controlSize(.small) }
        } buttons: {
            DSSheetPrimaryButton(loc.t("nextendo.friends.done"), action: close)
        }
    }

    private var host: some View {
        CardGroup(loc.t("nextendo.rooms.host"), footnote: loc.t("nextendo.rooms.hostNote")) {
            CardRow(loc.t("nextendo.rooms.game"), detail: "") {
                HStack(spacing: DS.Space.s) {
                    Picker(loc.t("nextendo.rooms.game"), selection: $game) {
                        ForEach(games, id: \.titleID) { Text($0.name).tag($0.titleID) }
                    }
                    .labelsHidden().frame(width: 240)
                    Button(loc.t("nextendo.rooms.open"), action: open)
                        .disabled(busy || game.isEmpty)
                        .padTarget("rooms.open", scope: "main", activate: open)
                        .launcherRowControls()
                }
            }
            if games.isEmpty { CardRow(loc.t("nextendo.noGames"), detail: "") { EmptyView() } }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private var join: some View {
        CardGroup(loc.t("nextendo.rooms.join")) {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text(loc.t("nextendo.rooms.joinNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DS.Space.s) {
                    TextField("nx2a-online://room/…", text: $link).textFieldStyle(.roundedBorder).onSubmit(enter)
                        .accessibilityLabel(loc.t("nextendo.rooms.join"))
                    Button(loc.t("nextendo.rooms.joinButton"), action: enter)
                        .disabled(busy || link.trimmingCharacters(in: .whitespaces).isEmpty)
                        .padTarget("rooms.join", scope: "main", activate: enter)
                        .launcherRowControls()
                }
                if let notice = p2p.notice {
                    DSRowMessageView(.warning(loc.nextendo(notice, server: "")))
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func current(_ room: OnlineRoom) -> some View {
        CardGroup(room.hosting ? loc.t("nextendo.rooms.hosting") : loc.t("nextendo.rooms.joined"), footnote: loc.t("nextendo.rooms.playNote")) {
            CardRow(name(room.titleID), detail: String(format: loc.t("nextendo.rooms.players"), String(room.players))) {
                HStack(spacing: DS.Space.s) {
                    if room.hosting {
                        Button(copied ? loc.t("nextendo.friends.copied") : loc.t("nextendo.rooms.copy")) { copy(room) }
                            .padTarget("rooms.copy", scope: "main") { copy(room) }
                    }
                    Button(room.hosting ? loc.t("nextendo.rooms.close") : loc.t("nextendo.rooms.leave")) { p2p.leaveRoom() }
                        .padTarget("rooms.leave", scope: "main") { p2p.leaveRoom() }
                }
            }
            if room.hosting {
                CardDivider()
                CardRow(loc.t("nextendo.rooms.code"), detail: "") {
                    Text(room.code).font(DS.Font.body.monospaced()).textSelection(.enabled)
                }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func name(_ titleID: String) -> String {
        games.first { $0.titleID.uppercased() == titleID.uppercased() }?.name ?? titleID
    }

    private func open() {
        busy = true
        Task {
            if await p2p.hostRoom(titleID: game), let room = p2p.room { copy(room) }
            busy = false
        }
    }

    private func enter() {
        busy = true
        Task {
            if await p2p.joinRoom(link) { link = "" }
            busy = false
        }
    }

    private func copy(_ room: OnlineRoom) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(room.link, forType: .string)
        copied = true
    }
}
