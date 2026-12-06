public enum NextendoFeature: String, CaseIterable, Sendable {
    case onlinePlay
    case friends
    case playHistory
    case presence

    public var scopes: [String] {
        switch self {
        case .onlinePlay: return ["game.matchmaking"]
        case .friends: return ["identity", "friends"]
        case .playHistory: return ["history"]
        case .presence: return ["presence"]
        }
    }

    public static let implemented: [NextendoFeature] = allCases

    public static func scope(for features: [NextendoFeature] = implemented) -> String {
        var seen = Set<String>()
        return features.flatMap(\.scopes).filter { seen.insert($0).inserted }.joined(separator: " ")
    }
}
