import SwiftUI
import NXCore
import NXModel

/// The player who plays now, in the top bar: a menu to switch players (PlayerProfileStore). It is absent while there is only
/// the default player. Adding, renaming and removing live in Settings > Library > Players (PlayersCard). Each player keeps their
/// own saves.
package struct PlayerPicker: View {
    @ObservedObject var players: PlayerProfileStore
    @EnvironmentObject var loc: Localizer

    package init(players: PlayerProfileStore, compact: Bool = false) { self.players = players; self.compact = compact }
    private let compact: Bool
    @State private var open = false

    /// The widest the menu's title may be.
    package static let maxWidth: CGFloat = 140

    /// Whether the bar shows a picker at all: not for the one default player.
    package static func isVisible(profileCount: Int) -> Bool { profileCount > 1 }

    package var body: some View {
        if Self.isVisible(profileCount: players.profiles.count) {
            let name = players.displayName(players.active)
            // A plain button and the launcher's own list, not a Menu: a macOS Menu draws its label as a system pop-up, which keeps
            // one symbol or word and drops the chip, the name and the player's colour.
            Button { open.toggle() } label: {
                if compact { chip { icon } } else {
                    ViewThatFits(in: .horizontal) {
                        chip { HStack(spacing: 7) {
                                icon; Text(name).font(.manrope(13.5, .semibold)).lineLimit(1).truncationMode(.tail)
                                // a pop-up: it shows the player in use, so the up and down chevron (Apple HIG)
                                Image(systemName: LauncherDropdownKind.popUp.indicator).font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(DS.Color.symbolDefault).accessibilityHidden(true)
                            }
                            .frame(maxWidth: Self.maxWidth, alignment: .leading) }
                        chip { icon }
                    }
                }
            }
            .buttonStyle(.plain).fixedSize()
            .popover(isPresented: $open, arrowEdge: .bottom) {
                let options = players.profiles.map { (value: $0.id, label: players.displayName($0)) }
                LauncherDropdownList(options: options, selection: players.activeID, label: loc.t("players.group"),
                                     choose: { players.select($0); open = false }, close: { open = false })
                    .frame(width: LauncherDropdownLayout.width(labels: options.map(\.label), button: 0),
                           height: min(LauncherDropdownLayout.contentHeight(rows: options.count), LauncherDropdownLayout.maxHeight))
                    .launcherAppearance()
            }
            .help(String(format: loc.t("players.current"), name))
            .accessibilityLabel(String(format: loc.t("players.current"), name))
            .padTarget("top.player", scope: "main", activate: { step(1) }, adjust: step)
            .padding(.trailing, 12)
        }
    }

    private func step(_ by: Int) {
        guard let index = players.profiles.firstIndex(where: { $0.id == players.activeID }), !players.profiles.isEmpty else { return }
        players.select(players.profiles[(index + by + players.profiles.count) % players.profiles.count].id)
    }

    /// The player in use, in their colour, so a wrong player shows before Play.
    private var icon: some View { PlayerAvatar(name: players.displayName(players.active), color: players.color(players.active)) }

    private func chip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12).frame(height: LauncherControl.height)
            .launcherGlass(in: DSPill())
            .overlay(DSPill().strokeBorder(PlayerColors.color(players.color(players.active)).opacity(0.8), lineWidth: 1.5))
            .contentShape(Capsule())
    }
}

/// Asks for a player's name: a new player, or a new name for `renaming`.
package struct PlayerNameSheet: View {
    @EnvironmentObject private var pad: PadFocus
    @ObservedObject var players: PlayerProfileStore
    let renaming: PlayerProfile?
    let close: () -> Void
    @EnvironmentObject var loc: Localizer
    @State private var name = ""
    @State private var color = 0
    @FocusState private var focused: Bool

    package init(players: PlayerProfileStore, renaming: PlayerProfile?, close: @escaping () -> Void) {
        self.players = players; self.renaming = renaming; self.close = close
    }

    private var valid: Bool { players.canUse(name: name, for: renaming?.id) }

    package var body: some View {
        DSSheet(title: loc.t(renaming == nil ? "players.newTitle" : "players.renameTitle"), message: renaming == nil ? loc.t("players.newNote") : "") {
            VStack(alignment: .leading, spacing: DS.Space.m) { nameField; colorChoice }
        } buttons: {
            Button(loc.t("players.cancel"), action: close).keyboardShortcut(.cancelAction)
                .buttonStyle(DSSecondaryButtonStyle())
                .padTarget("playername.cancel", scope: "playername", activate: close)
            DSSheetPrimaryButton(loc.t("players.save"), action: commit)
                .disabled(!valid)
                .padTarget("playername.save", scope: "playername", focusColor: DS.Color.accentOn, enabled: valid, activate: commit)
        }
        .padScope("playername", pad)
        .onAppear {
            if let renaming { name = players.displayName(renaming); color = players.color(renaming) }
            else { color = PlayerProfile.freeColor(taken: players.profiles.map(\.color)) }
            focused = true
            pad.scope = "playername"
        }
    }

    private var nameField: some View {
        TextField(loc.t("players.name"), text: $name)
            .textFieldStyle(.plain).font(DS.Font.body).foregroundStyle(DS.Color.textPrimary)
            .padding(.horizontal, DS.Space.s).frame(height: DS.Control.height)
            .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip).strokeBorder(focused ? DS.Color.accent : DS.Color.separator))
            .focused($focused)
            .onSubmit(commit)
            .accessibilityLabel(loc.t("players.name"))
            .padTarget("playername.field", scope: "playername", radius: DS.Radius.chip) { focused = true }
    }

    /// The player's colour: one disc per colour of the palette, the chosen one ringed and showing the player's initial.
    private var colorChoice: some View {
        HStack(spacing: DS.Space.s) {
            ForEach(PlayerColors.palette.indices, id: \.self) { index in
                let chosen = index == color
                Button { color = index } label: {
                    PlayerAvatar(name: chosen ? name : "", color: index, size: 26)
                        .padding(3)
                        .overlay(Circle().strokeBorder(chosen ? DS.Color.textPrimary : .clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc.t(PlayerColors.palette[index].key))
                .accessibilityAddTraits(chosen ? .isSelected : [])
                .padTarget("playername.color.\(index)", scope: "playername", radius: 16) { color = index }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(loc.t("players.color"))
    }

    private func commit() {
        guard valid else { return }
        if let renaming {
            players.rename(renaming.id, to: name)
            players.setColor(renaming.id, to: color)
        } else if let profile = players.create(name: name) {
            players.setColor(profile.id, to: color)
        }
        close()
    }
}
