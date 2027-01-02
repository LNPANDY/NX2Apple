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

    /// The widest the menu's title may be.
    package static let maxWidth: CGFloat = 140

    /// Whether the bar shows a picker at all: not for the one default player.
    package static func isVisible(profileCount: Int) -> Bool { profileCount > 1 }

    package var body: some View {
        if Self.isVisible(profileCount: players.profiles.count) {
            let name = players.displayName(players.active)
            let options = players.profiles.map { (value: $0.id, label: players.displayName($0)) }
            LauncherDropdown(options: options, selection: players.activeID, label: loc.t("players.group"), choose: players.select) { open in
                face(name: name, open: open)
                    .launcherHover()
            }
            .help(String(format: loc.t("players.current"), name))
            .padTarget("top.player", scope: "main", activate: { step(1) }, adjust: step)
            .padding(.trailing, 12)
        }
    }

    private func step(_ by: Int) {
        guard let index = players.profiles.firstIndex(where: { $0.id == players.activeID }), !players.profiles.isEmpty else { return }
        players.select(players.profiles[(index + by + players.profiles.count) % players.profiles.count].id)
    }

    private func face(name: String, open: Bool) -> some View {
        Group {
            if compact {
                chip(open: open, square: true) { icon }
            } else {
                ViewThatFits(in: .horizontal) {
                    chip(open: open) {
                        HStack(spacing: 7) {
                            icon
                            Text(name).font(.manrope(13.5, .semibold)).lineLimit(1).truncationMode(.tail)
                            // a pop-up: it shows the player in use, so the up and down chevron (Apple HIG)
                            Image(systemName: LauncherDropdownKind.popUp.indicator).font(.system(size: 10, weight: .bold))
                                .foregroundStyle(DS.Color.symbolDefault).accessibilityHidden(true)
                        }
                        .frame(maxWidth: Self.maxWidth, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    chip(open: open, square: true) { icon }
                }
            }
        }
        .foregroundStyle(LauncherPalette.text)
    }

    /// The player in use, in their colour, so a wrong player shows before Play.
    private var icon: some View { PlayerAvatar(name: players.displayName(players.active), color: PlayerColors.color(players.active)) }

    private func chip<Content: View>(open: Bool, square: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, square ? 0 : 12)
            .frame(width: square ? LauncherControl.height : nil, height: LauncherControl.height)
            .launcherGlass(in: DSPill(), fallback: open ? LauncherPalette.secondaryPressed : nil,
                           border: open ? LauncherPalette.dropdownOpenBorder : nil)
            .overlay { if open && LauncherGlass.live { DSPill().strokeBorder(LauncherPalette.dropdownOpenBorder) } }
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
    @FocusState private var focused: Bool

    package init(players: PlayerProfileStore, renaming: PlayerProfile?, close: @escaping () -> Void) {
        self.players = players; self.renaming = renaming; self.close = close
    }

    private var valid: Bool { players.canUse(name: name, for: renaming?.id) }
    private var invalidReason: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !AccountUsersRegistry.isValidNickname(trimmed) {
            return loc.t("players.nameInvalid")
        }
        return nil
    }

    package var body: some View {
        DSSheet(title: loc.t(renaming == nil ? "players.newTitle" : "players.renameTitle"), message: renaming == nil ? loc.t("players.newNote") : "") {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                TextField(loc.t("players.name"), text: $name)
                    .textFieldStyle(.plain).font(DS.Font.body).foregroundStyle(DS.Color.textPrimary)
                    .padding(.horizontal, DS.Space.s).frame(height: DS.Control.height)
                    .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip).strokeBorder(focused ? DS.Color.accent : DS.Color.separator))
                    .focused($focused)
                    .onSubmit(commit)
                    .accessibilityLabel(loc.t("players.name"))
                    .padTarget("playername.field", scope: "playername", radius: DS.Radius.chip) { focused = true }
                if let invalidReason {
                    Text(invalidReason)
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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
            if let renaming { name = players.displayName(renaming) }
            focused = true
            pad.scope = "playername"
        }
    }

    private func commit() {
        guard valid else { return }
        if let renaming { players.rename(renaming.id, to: name) } else { players.create(name: name) }
        close()
    }
}
