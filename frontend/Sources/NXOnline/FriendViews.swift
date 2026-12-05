import SwiftUI
import NXCore
import NXLauncher
import NXModel
import NextendoKit

/// A player's picture from Nextendo, on their profile colour with their initial until it loads, and their presence as a dot.
struct FriendAvatar: View {
    let url: URL?
    let name: String
    let color: String?
    var status: NextendoPresence.Status?
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            Circle().fill(Color(profileHex: color) ?? DS.Color.surfaceRaised)
            Text(name.prefix(1).uppercased()).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(DS.Color.textPrimary)
            if let url {
                AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { Color.clear }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(DS.Color.separator))
        .overlay(alignment: .bottomTrailing) {
            if let status, status != .offline {
                Circle().fill(status.tone).frame(width: size * 0.3, height: size * 0.3)
                    .overlay(Circle().strokeBorder(DS.Color.background, lineWidth: 2))
            }
        }
        .accessibilityHidden(true)
    }
}

extension NextendoPresenceFeed.Visibility {
    /// The dot the player's own picture shows for the choice: none when they appear offline.
    var status: NextendoPresence.Status { self == .offline ? .offline : self == .online ? .online : .playing }
}

extension NextendoPresence.Status {
    /// Playing in the success colour, online in the info colour.
    var tone: Color { self == .playing ? DS.Color.statusSuccess : DS.Color.statusInfo }
}

extension Color {
    /// A profile colour as Nextendo gives it, #RRGGBB.
    init?(profileHex hex: String?) {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
}

extension Localizer {
    /// What a player is doing, in a row's secondary line.
    func presence(_ presence: NextendoPresence) -> String {
        switch presence.status {
        case .offline: return t("nextendo.friends.offline")
        case .online: return t("nextendo.friends.online")
        case .playing:
            let game = presence.game.isEmpty ? presence.titleID : presence.game
            let line = game.isEmpty ? t("nextendo.friends.playingGame") : String(format: t("nextendo.friends.playing"), game)
            return presence.detail.isEmpty ? line : "\(line) · \(presence.detail)"
        }
    }

    /// How long a game was played and when last, in a row's secondary line.
    func played(_ game: NextendoPlayed) -> String {
        let locale = Locale(identifier: lang.locales.first ?? lang.code)
        var calendar = Calendar.current
        calendar.locale = locale
        let duration = DateComponentsFormatter()
        duration.calendar = calendar
        duration.unitsStyle = .abbreviated
        duration.allowedUnits = game.seconds >= 3600 ? [.hour] : [.minute]
        var parts = [String(format: t("nextendo.friends.played"), duration.string(from: TimeInterval(max(game.seconds, 60))) ?? "")]
        if let last = game.lastPlayed { parts.append(last.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale))) }
        return parts.joined(separator: " · ")
    }
}
