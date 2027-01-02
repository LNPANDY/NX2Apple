import SwiftUI
import NXCore

/// The players' colours (tokens.json, `color.player`). A player's colour follows their Switch user slot, which never changes, so
/// adding or removing a player recolours no one.
package enum PlayerColors {
    package static let palette: [Color] = [
        DS.Color.playerBlue, DS.Color.playerOrange, DS.Color.playerLime, DS.Color.playerPink,
        DS.Color.playerTeal, DS.Color.playerViolet, DS.Color.playerGold, DS.Color.playerSilver,
    ]

    /// The colour of `profile`: slot 1 (the default player) is the first one.
    package static func color(_ profile: PlayerProfile) -> Color { palette[(profile.effectiveSlot - 1) % palette.count] }
}

/// A player at a glance: a disc in their colour with the first letter of their name.
package struct PlayerAvatar: View {
    package init(name: String, color: Color, size: CGFloat = 20) { self.name = name; self.color = color; self.size = size }
    private let name: String
    private let color: Color
    private let size: CGFloat

    package static func initial(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }

    package var body: some View {
        Circle().fill(color)
            .overlay(Text(Self.initial(name)).font(.manrope(size * 0.55, .bold)).foregroundStyle(DS.Color.accentOn))
            .frame(width: size, height: size)
            .accessibilityHidden(true)   // the control the avatar sits in says the name
    }
}
