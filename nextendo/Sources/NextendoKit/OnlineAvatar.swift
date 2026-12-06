import Foundation
import BurrowKit

public enum OnlineAvatar: Equatable, Hashable, Sendable {
    case animal(String)
    case picture(String)

    init(_ avatar: Avatar) {
        switch avatar {
        case .animal(let name): self = .animal(name)
        case .picture(let hash): self = .picture(hash.hex)
        }
    }
}

public enum AvatarAnimals {
    public static let all: [(name: String, emoji: String)] = [
        ("Otter", "🦦"), ("Panda", "🐼"), ("Fox", "🦊"), ("Koala", "🐨"), ("Penguin", "🐧"), ("Owl", "🦉"),
        ("Rabbit", "🐰"), ("Turtle", "🐢"), ("Squid", "🦑"), ("Hedgehog", "🦔"), ("Dolphin", "🐬"), ("Lynx", "🐱"),
    ]

    public static var names: [String] { all.map(\.name) }

    public static func emoji(_ name: String) -> String? { all.first { $0.name == name }?.emoji }

    public static func animal(inName name: String) -> String? {
        let last = name.split(separator: " ").last.map(String.init) ?? ""
        return emoji(last) == nil ? nil : last
    }

    public static func animal(forKey id: String) -> String { all[Int(seed(id) % UInt64(all.count))].name }

    public static func color(forKey id: String) -> String {
        let hue = Double((seed(id) >> 16) % 360) / 360
        let (r, g, b) = rgb(hue: hue, saturation: 0.42, brightness: 0.86)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    public static func madeUpName() -> String {
        "\(adjectives.randomElement()!) \(names.randomElement()!)"
    }

    private static let adjectives = ["Sunny", "Lucky", "Brave", "Cosy", "Swift", "Merry", "Clever", "Gentle", "Bouncy", "Sleepy", "Jolly", "Mighty"]

    private static func seed(_ id: String) -> UInt64 {
        id.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    private static func rgb(hue: Double, saturation s: Double, brightness v: Double) -> (Double, Double, Double) {
        let h = hue * 6, i = floor(h), f = h - i
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch Int(i) % 6 {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }
}

extension OnlinePlayer {
    public var avatarEmoji: String? {
        guard let id = key.p2p else { return nil }
        if case .animal(let name) = avatar, let emoji = AvatarAnimals.emoji(name) { return emoji }
        return AvatarAnimals.emoji(AvatarAnimals.animal(forKey: id))
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
