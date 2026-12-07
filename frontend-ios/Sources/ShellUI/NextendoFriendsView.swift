import NextendoKit
import SwiftUI

struct OnlineFriendsView: View {
    @ObservedObject var friends: OnlineFriends
    @ObservedObject var presence: NextendoPresenceFeed
    @ObservedObject private var p2p: P2PFriends
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var nameDraft = ""
    @State private var renaming = false
    @State private var forgetting = false
    @State private var choosingAvatar = false

    init(friends: OnlineFriends = .shared, presence: NextendoPresenceFeed = .shared) {
        self.friends = friends
        self.presence = presence
        p2p = friends.p2p
    }

    var body: some View {
        NavigationStack {
            Form {
                if p2p.ready {
                    if let phrase = p2p.recoveryPhrase { RecoveryPhraseSection(p2p: p2p, phrase: phrase) }
                    profile
                    addFriend
                    if !friends.list.requests.isEmpty { requests }
                    if !friends.list.sent.isEmpty {
                        Section(ShellStrings.text("Sent requests")) {
                            ForEach(friends.list.sent) { FriendLine(player: $0, detail: ShellStrings.text("Waiting for an answer"), friends: friends) }
                        }
                    }
                    friendList
                    if !friends.played.isEmpty {
                        Section(ShellStrings.text("Recently played")) {
                            ForEach(friends.played.prefix(5)) { PlayedLine(game: $0) }
                        }
                    }
                    if !friends.blocked.isEmpty { blocked }
                    NextendoAccountSection(friendsRow: false)
                    DevicesSection(p2p: p2p)
                } else {
                    PlayerSetupSection(p2p: p2p)
                    NextendoAccountSection(friendsRow: false)
                }
                if canForget { forgetSection }
            }
            .confirmationDialog(ShellStrings.text("Forget this identity? Your key, your friends and your name are deleted from this device, and you start again as someone new."),
                                isPresented: $forgetting, titleVisibility: .visible) {
                Button(ShellStrings.text("Forget this identity"), role: .destructive) {
                    Task { await p2p.forget(); await friends.reload() }
                }
                Button(ShellStrings.text("Cancel"), role: .cancel) {}
            }
            .navigationTitle(ShellStrings.text("Friends"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(ShellStrings.text("Done")) { dismiss() }.accessibilityIdentifier("friends.done")
                }
            }
            .refreshable { await friends.reload() }
            .task { await friends.reload() }
        }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .presentationSizing(.form)
        .presentationDragIndicator(.visible)
    }

    private var canForget: Bool {
        switch p2p.phase {
        case .ready, .removed, .failed: true
        case .closed, .opening, .needsSetup: false
        }
    }

    private var forgetSection: some View {
        Section {
            Button(ShellStrings.text("Forget this identity"), role: .destructive) { forgetting = true }
                .accessibilityIdentifier("friends.forget")
        } footer: {
            Text(ShellStrings.text("Connections that cannot go direct use n0's free public relay. Another one can be set in online-server.json."))
        }
    }

    private var profile: some View {
        Section {
            HStack(spacing: 12) {
                Button { choosingAvatar = true } label: {
                    FriendPicture(player: friends.me, friends: friends, size: 52, status: presence.visibility.status)
                        .overlay(alignment: .bottomLeading) {
                            Image(systemName: "pencil.circle.fill").font(.system(size: 17)).symbolRenderingMode(.palette)
                                .foregroundStyle(.primary, ShellPalette.background)
                        }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(ShellStrings.text("Change avatar"))
                .accessibilityIdentifier("friends.avatar")
                .sheet(isPresented: $choosingAvatar) { AvatarChooserView(p2p: p2p) }
                VStack(alignment: .leading, spacing: 2) {
                    Button { nameDraft = p2p.name; renaming = true } label: {
                        HStack(spacing: 4) {
                            Text(friends.me?.displayName ?? "").font(.headline).foregroundStyle(.primary)
                            Image(systemName: "pencil").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless).accessibilityIdentifier("friends.rename")
                    if let code = friends.me?.friendCode {
                        Text(verbatim: "\(ShellStrings.text("Friend code")) \(code)").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                    }
                }
                Spacer()
            }
            if renaming { nameRow }
            if let invite = URL(string: friends.invite), !friends.invite.isEmpty {
                ShareLink(item: invite) {
                    Label(ShellStrings.text("Share invite link"), systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("friends.share")
            }
            Picker(ShellStrings.text("What friends see"), selection: $presence.visibility) {
                Text(ShellStrings.text("My game")).tag(NextendoPresenceFeed.Visibility.playing)
                Text(ShellStrings.text("Online only")).tag(NextendoPresenceFeed.Visibility.online)
                Text(ShellStrings.text("Appear offline")).tag(NextendoPresenceFeed.Visibility.offline)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("friends.status")
        } header: {
            Text(ShellStrings.text("What friends see"))
        } footer: {
            Text(visibilityNote)
        }
    }

    private var nameRow: some View {
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = !draft.isEmpty && draft != p2p.name
        return HStack {
            TextField(ShellStrings.text("Your name"), text: $nameDraft).submitLabel(.done).onSubmit(saveName)
                .accessibilityIdentifier("friends.name")
            if changed {
                Button(ShellStrings.text("Save"), action: saveName)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("friends.name.keep")
            }
        }
    }

    private func saveName() {
        let draft = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renaming = false
        guard !draft.isEmpty, draft != p2p.name else { return }
        Task { await p2p.setName(draft) }
    }

    private var visibilityNote: String {
        switch presence.visibility {
        case .playing: return ShellStrings.text("While you play, friends see the game, with the app's name.")
        case .online: return ShellStrings.text("While you play, friends see you online but not the game.")
        case .offline: return ShellStrings.text("Friends see you offline.")
        }
    }

    private var addFriend: some View {
        Section {
            HStack {
                TextField("nx2a-online://friend/…", text: $code)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit(send)
                    .accessibilityIdentifier("friends.code")
                Button(ShellStrings.text("Send request"), action: send)
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("friends.send")
            }
        } header: {
            Text(ShellStrings.text("Add a friend"))
        } footer: {
            Text(friends.notice.map { $0.text(server: friends.serverName) } ?? ShellStrings.text("Paste the invite link a friend sent you, or their friend code on \(friends.serverName) while you are signed in."))
        }
    }

    private func send() {
        Task { if await friends.sendRequest(code) { code = "" } }
    }

    private var requests: some View {
        Section(ShellStrings.text("Friend requests")) {
            ForEach(friends.list.requests) { player in
                FriendLine(player: player, detail: player.friendCode, code: true, friends: friends) {
                    ViewThatFits(in: .horizontal) {
                        RequestButtons(player: player, friends: friends, iconOnly: false)
                        RequestButtons(player: player, friends: friends, iconOnly: true)
                    }
                }
            }
        }
    }

    private var friendList: some View {
        Section {
            ForEach(friends.list.sortedFriends) { friend in
                NavigationLink {
                    NextendoFriendDetail(friend: friend, friends: friends)
                } label: {
                    FriendLine(player: friend, detail: friend.presence.text, friends: friends) {
                        if let room = friend.presence.room, p2p.room?.link != room {
                            Button(ShellStrings.text("Join")) { Task { await OnlineLinks.join(room, friends: p2p) } }
                                .buttonStyle(.borderless).accessibilityIdentifier("friends.join.\(friend.key.tag)")
                        }
                        if friend.favorite { Image(systemName: "star.fill").foregroundStyle(.secondary) }
                    }
                }
                .accessibilityIdentifier("friends.friend.\(friend.key.tag)")
            }
        } header: {
            Text(ShellStrings.text("Friends"))
        } footer: {
            if friends.list.friends.isEmpty { Text(ShellStrings.text("No friends yet. Send your invite link to a friend, or paste theirs above.")) }
        }
    }

    private var blocked: some View {
        Section(ShellStrings.text("Blocked players")) {
            ForEach(friends.blocked) { player in
                FriendLine(player: player, detail: player.friendCode, code: true, friends: friends) {
                    Button(ShellStrings.text("Unblock")) { Task { await friends.perform(.unblock, on: player) } }.buttonStyle(.bordered)
                }
            }
        }
    }
}

struct NextendoFriendDetail: View {
    let friend: OnlinePlayer
    @ObservedObject var friends: OnlineFriends
    @Environment(\.dismiss) private var dismiss
    @State private var asking: NextendoFriendAction?

    var body: some View {
        Form {
            Section {
                FriendLine(player: friend, detail: friend.presence.text, friends: friends)
            }
            Section(ShellStrings.text("Play history")) {
                let history = friends.histories[friend.key] ?? []
                if history.isEmpty { Text(ShellStrings.text("No games played yet")).foregroundStyle(.secondary) }
                ForEach(history) { PlayedLine(game: $0) }
            }
            Section {
                Button(current.favorite ? ShellStrings.text("Remove from favourites") : ShellStrings.text("Add to favourites")) {
                    Task { await friends.setFavorite(!current.favorite, for: friend) }
                }
                if friend.key.p2p != nil {
                    Button(current.muted ? ShellStrings.text("Unmute") : ShellStrings.text("Mute")) {
                        Task { await friends.p2p.setMuted(!current.muted, for: friend) }
                    }
                    .accessibilityIdentifier("friends.mute")
                }
                Button(ShellStrings.text("Remove friend"), role: .destructive) { asking = .remove }
                Button(ShellStrings.text("Block"), role: .destructive) { asking = .block }
            }
        }
        .navigationTitle(friend.displayName)
        .task { await friends.loadHistory(of: friend) }
        .confirmationDialog(question, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible) {
            if let action = asking {
                Button(action == .block ? ShellStrings.text("Block") : ShellStrings.text("Remove friend"), role: .destructive) {
                    Task {
                        await friends.perform(action, on: friend)
                        dismiss()
                    }
                }
            }
            Button(ShellStrings.text("Cancel"), role: .cancel) {}
        }
    }

    private var current: OnlinePlayer { friends.list.friends.first { $0.key == friend.key } ?? friend }

    private var question: String {
        let name = friend.displayName
        return asking == .block ? ShellStrings.text("Block \(name)? They leave your friends and cannot send you requests.")
                                : ShellStrings.text("Remove \(name) from your friends?")
    }
}

struct RequestButtons: View {
    let player: OnlinePlayer
    let friends: OnlineFriends
    let iconOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button { Task { await friends.perform(.decline, on: player) } } label: {
                Label(ShellStrings.text("Decline"), systemImage: "xmark")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(ShellStrings.text("Decline"))
            Button { Task { await friends.perform(.accept, on: player) } } label: {
                Label(ShellStrings.text("Accept"), systemImage: "checkmark")
            }
            .buttonStyle(.borderedProminent).tint(ShellPalette.cream).foregroundStyle(.black)
            .accessibilityLabel(ShellStrings.text("Accept"))
        }
        .labelStyle(RequestLabelStyle(iconOnly: iconOnly))
        .controlSize(.small)
        .lineLimit(1)
        .fixedSize()
    }
}

struct RequestLabelStyle: LabelStyle {
    let iconOnly: Bool

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if iconOnly { configuration.icon } else { configuration.title }
    }
}

struct FriendLine<Trailing: View>: View {
    let player: OnlinePlayer
    let detail: String
    let code: Bool
    let friends: OnlineFriends
    let trailing: Trailing

    init(player: OnlinePlayer, detail: String, code: Bool = false, friends: OnlineFriends,
         @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.player = player
        self.detail = detail
        self.code = code
        self.friends = friends
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            FriendPicture(player: player, friends: friends, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(player.displayName).lineLimit(1)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        .fixedSize(horizontal: code, vertical: false)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

struct FriendPicture: View {
    let player: OnlinePlayer?
    let friends: OnlineFriends
    let size: CGFloat
    var status: OnlinePresence.Status?

    var body: some View {
        ZStack {
            Circle().fill(Color(profileHex: player?.color) ?? ShellPalette.muted.opacity(0.35))
            if let emoji = player?.avatarEmoji {
                Text(emoji).font(.system(size: size * 0.6))
            } else {
                Text((player?.displayName ?? "").prefix(1).uppercased()).font(.system(size: size * 0.42, weight: .semibold))
            }
            if let player {
                AsyncImage(url: friends.avatarURL(player)) { image in image.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if let status = status ?? player?.presence.status, status != .offline {
                Circle().fill(status == .playing ? ShellPalette.ready : ShellPalette.cream)
                    .frame(width: size * 0.3, height: size * 0.3)
                    .overlay(Circle().stroke(ShellPalette.background, lineWidth: 2))
            }
        }
        .accessibilityHidden(true)
    }
}

struct PlayedLine: View {
    let game: PlayedGame

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(game.name)
            Text(summary).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = game.seconds >= 3600 ? [.hours] : [.minutes]
        let duration = Duration.seconds(max(game.seconds, 60)).formatted(.units(allowed: units, width: .abbreviated))
        let total = ShellStrings.text("\(duration) in all")
        guard let last = game.lastPlayed else { return total }
        return "\(total) · \(last.formatted(date: .abbreviated, time: .omitted))"
    }
}

extension OnlinePresence {
    var text: String {
        switch status {
        case .offline: return ShellStrings.text("Offline")
        case .online: return ShellStrings.text("Online")
        case .playing:
            let name = game.isEmpty ? titleID : game
            let line = name.isEmpty ? ShellStrings.text("Playing a game") : ShellStrings.text("Playing \(name)")
            return detail.isEmpty ? line : "\(line) · \(detail)"
        }
    }
}

extension Color {
    init?(profileHex hex: String?) {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}

extension NextendoPresenceFeed.Visibility {
    var status: OnlinePresence.Status { self == .offline ? .offline : self == .online ? .online : .playing }
}
