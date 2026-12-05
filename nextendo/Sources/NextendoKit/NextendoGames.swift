import Foundation

/// The games a player turned online play on for, by title ID, and what the host needs to know about the games known to play
/// online through Nextendo.
public struct NextendoGames {
    public static let defaultsKey = "nextendo.onlineGames"

    /// The `aud` claim each game expects in its id token, by base title ID.
    public static let audiences: [String: String] = [
        "0400C3F00006E000": "ed9e2f05d286f7b8"
    ]

    /// Games seen playing online on nxnative, with the version Nextendo's servers accept.
    public static let tested: [String: String] = [
        "0400C3F00006E000": "1.8.0"
    ]

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var enabled: Set<String> { Set(defaults.stringArray(forKey: Self.defaultsKey) ?? []) }

    public func isEnabled(_ titleID: String) -> Bool { enabled.contains(Self.key(titleID)) }

    public func set(_ titleID: String, _ on: Bool) {
        var all = enabled
        if on { all.insert(Self.key(titleID)) } else { all.remove(Self.key(titleID)) }
        defaults.set(all.sorted(), forKey: Self.defaultsKey)
    }

    public static func key(_ titleID: String) -> String { titleID.trimmingCharacters(in: .whitespaces).uppercased() }
}
