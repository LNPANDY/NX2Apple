import Foundation

public enum BookmarkResolution: Equatable, Sendable {
    case none
    case url(URL)
    /// A bookmark exists but does not resolve (the app is signed differently): ask the player to pick again.
    case stale
}

/// One security-scoped bookmark in a game's defaults, as dm/ios/Sources/DataBookmark.m keeps them: the key
/// `pickedDataBookmark` for the game data and `cloudSavesBookmark` for the cloud-save folder. The bookmark is written
/// with the picker's scope switched on, must resolve again before it is kept, and its scope is held for the session once
/// resolved. A bookmark the system calls stale but still resolves is rewritten.
@MainActor public final class BookmarkStore {
    public static let gameDataKey = "pickedDataBookmark"
    public static let cloudSavesKey = "cloudSavesBookmark"

    struct ScopeAccess: Sendable {
        var start: @Sendable (URL) -> Bool
        var stop: @Sendable (URL) -> Void

        static let system = ScopeAccess(
            start: { $0.startAccessingSecurityScopedResource() },
            stop: { $0.stopAccessingSecurityScopedResource() }
        )
    }

    typealias BookmarkResolver = @Sendable (Data, URL.BookmarkResolutionOptions) throws -> (url: URL, isStale: Bool)

    private static let systemBookmarkResolver: BookmarkResolver = { data, options in
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    private let defaults: UserDefaults
    private let key: String
    private let scope: ScopeAccess
    private let bookmarkResolver: BookmarkResolver
    // MainActor owns the cache. The lease balances only successful starts, including
    // failed picker transactions and destruction from a nonisolated context.
    private final class Lease {
        let url: URL
        let scope: ScopeAccess
        init?(_ url: URL, scope: ScopeAccess) {
            guard scope.start(url) else { return nil }
            self.url = url
            self.scope = scope
        }
        deinit { scope.stop(url) }
    }

    private struct CachedBookmark {
        let data: Data
        let url: URL
        let lease: Lease?
    }
    private var cached: CachedBookmark?

    public convenience init(defaults: UserDefaults, key: String) {
        self.init(defaults: defaults, key: key, scope: .system, bookmarkResolver: Self.systemBookmarkResolver)
    }

    init(
        defaults: UserDefaults,
        key: String,
        scope: ScopeAccess,
        bookmarkResolver: @escaping BookmarkResolver = BookmarkStore.systemBookmarkResolver
    ) {
        self.defaults = defaults
        self.key = key
        self.scope = scope
        self.bookmarkResolver = bookmarkResolver
    }

    #if os(macOS)
    private static let createOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
    private static let resolveOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
    #else
    private static let createOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif

    public var hasBookmark: Bool { (defaults.data(forKey: key)?.isEmpty ?? true) == false }

    /// Stores a bookmark for a URL the player just picked. False when the system refuses one or it does not resolve back.
    @discardableResult public func store(_ url: URL) -> Bool {
        let lease = Lease(url, scope: scope)
        guard let data = try? url.bookmarkData(options: Self.createOptions, includingResourceValuesForKeys: nil, relativeTo: nil),
              let resolved = try? bookmarkResolver(data, Self.resolveOptions) else { return false }
        cached = CachedBookmark(data: data, url: resolved.url, lease: lease)
        defaults.set(data, forKey: key)
        return true
    }

    public func resolve() -> BookmarkResolution {
        guard let data = defaults.data(forKey: key), !data.isEmpty else {
            cached = nil
            return .none
        }
        if let cached, cached.data == data, FileManager.default.fileExists(atPath: cached.url.path) {
            return .url(cached.url)
        }
        guard let resolved = try? bookmarkResolver(data, Self.resolveOptions) else {
            cached = nil
            return .stale
        }
        let url = resolved.url
        let lease = Lease(url, scope: scope)
        var activeData = data
        if resolved.isStale, let renewed = try? url.bookmarkData(
            options: Self.createOptions, includingResourceValuesForKeys: nil, relativeTo: nil
        ) {
            activeData = renewed
            defaults.set(renewed, forKey: key)
        }
        cached = CachedBookmark(data: activeData, url: url, lease: lease)
        return .url(url)
    }

    public func clear() {
        cached = nil
        defaults.removeObject(forKey: key)
    }
}
