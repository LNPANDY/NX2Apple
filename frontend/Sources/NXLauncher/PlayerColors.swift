import SwiftUI

/// The players' colours (tokens.json, `color.player`), in the order of `PlayerProfile.color`, with the name each one has in a
/// menu or for VoiceOver.
package enum PlayerColors {
    package static let palette: [(color: Color, key: String)] = [
        (DS.Color.playerBlue, "players.color.blue"),
        (DS.Color.playerViolet, "players.color.violet"),
        (DS.Color.playerPink, "players.color.pink"),
        (DS.Color.playerOrange, "players.color.orange"),
        (DS.Color.playerTeal, "players.color.teal"),
        (DS.Color.playerLime, "players.color.lime"),
    ]

    package static func color(_ index: Int) -> Color { palette[((index % palette.count) + palette.count) % palette.count].color }
}

/// A player at a glance: a disc in their colour with the first letter of their name, in the top bar, on Play and in the
/// player's sheet.
package struct PlayerAvatar: View {
    package init(name: String, color: Int, size: CGFloat = 20) { self.name = name; self.color = color; self.size = size }
    private let name: String
    private let color: Int
    private let size: CGFloat

    package static func initial(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }

    package var body: some View {
        Circle().fill(PlayerColors.color(color))
            .overlay(Text(Self.initial(name)).font(.manrope(size * 0.55, .bold)).foregroundStyle(DS.Color.accentOn))
            .frame(width: size, height: size)
            .accessibilityHidden(true)   // the name is said by the control the avatar sits in
    }
}
