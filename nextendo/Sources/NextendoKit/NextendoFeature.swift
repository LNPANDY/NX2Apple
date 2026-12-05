/// What the launcher does with a Nextendo account. Each feature names the OAuth scopes it needs, and the sign-in asks for
/// the scopes of the implemented features only, so a feature added here brings its scope with it.
public enum NextendoFeature: String, CaseIterable, Sendable {
    case onlinePlay

    public var scopes: [String] {
        switch self {
        case .onlinePlay: return ["game.matchmaking"]
        }
    }

    public static let implemented: [NextendoFeature] = allCases

    public static func scope(for features: [NextendoFeature] = implemented) -> String {
        var seen = Set<String>()
        return features.flatMap(\.scopes).filter { seen.insert($0).inserted }.joined(separator: " ")
    }
}
