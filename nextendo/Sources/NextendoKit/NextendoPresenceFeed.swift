import Foundation

/// Tells the player's friends which game they are playing while it runs, on the fork's own network and on Nextendo while signed in:
/// Nextendo shows a presence for 90 seconds, so it is sent again every minute, and set back to offline when the game ends. The player picks what friends see on the friends page.
@MainActor
public final class NextendoPresenceFeed: ObservableObject {
    /// What friends see while the player plays, the player's choice on the friends page.
    public enum Visibility: String, CaseIterable, Sendable {
        /// Online, and the game (the default, as on a console).
        case playing
        /// Online, without the game.
        case online
        /// Offline.
        case offline
    }

    public static let shared = NextendoPresenceFeed()
    static let visibilityKey = "nextendo.presence"

    /// Kept, and sent at once when a game runs.
    @Published public var visibility: Visibility {
        didSet {
            defaults.set(visibility.rawValue, forKey: Self.visibilityKey)
            if let running = current { Task { await send(presence(running)) } }
        }
    }

    private let session: NextendoSession
    private let p2p: P2PFriends
    private let defaults: UserDefaults
    private var feed: Task<Void, Never>?
    /// The title ID of the game the presence follows now.
    private var current: String?

    public init(session: NextendoSession = .shared, p2p: P2PFriends = .shared, defaults: UserDefaults = .standard) {
        self.session = session
        self.p2p = p2p
        self.defaults = defaults
        visibility = defaults.string(forKey: Self.visibilityKey).flatMap(Visibility.init(rawValue:)) ?? .playing
    }

    /// Follows `titleID` from when `running` first says the game runs (a start that fails shows nothing) until it says the game
    /// ended, checked every few seconds at first, then each time the presence is sent. The game started last replaces any other.
    public func playing(_ titleID: String, while running: @escaping @MainActor () -> Bool) {
        feed?.cancel()
        current = nil
        let config = session.api.config
        let key = NextendoGames.key(titleID)
        feed = Task {
            guard await Self.wait(seconds: config.presenceStartWait, until: running) else { return }
            current = key
            repeat {
                await send(presence(key))
                try? await Task.sleep(nanoseconds: UInt64(config.presenceInterval * 1_000_000_000))
            } while !Task.isCancelled && running()
            guard !Task.isCancelled else { return }
            current = nil
            await send(.offline)
        }
    }

    func presence(_ titleID: String) -> OnlinePresence {
        switch visibility {
        case .playing: return OnlinePresence(status: .playing, titleID: titleID)
        case .online: return OnlinePresence(status: .online)
        case .offline: return .offline
        }
    }

    /// True once `condition` holds, false when it did not within `seconds` or the task was cancelled.
    private static func wait(seconds: TimeInterval, until condition: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !Task.isCancelled {
            if condition() { return true }
            if Date() >= end { return false }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return false
    }

    private func send(_ presence: OnlinePresence) async {
        await p2p.share(presence)
        guard session.signedIn else { return }
        let api = session.api
        _ = try? await session.authorized { try await api.publish(presence, access: $0) }
    }
}
