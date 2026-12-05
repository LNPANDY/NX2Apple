import Foundation
import Security

/// Where the refresh token lives between launches. Nothing else of the sign-in is kept, and no token is ever logged.
public protocol NextendoTokenStore: Sendable {
    func load() -> String?
    func save(_ token: String?)
}

/// A file only the user can read (0600 in a 0700 folder). The Mac app is signed ad hoc, so a keychain item would ask for the
/// password again after every update, when the app's signature changes.
public struct NextendoFileTokenStore: NextendoTokenStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> String? {
        guard let data = try? Data(contentsOf: url), let s = String(data: data, encoding: .utf8) else { return nil }
        let token = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    public func save(_ token: String?) {
        let fm = FileManager.default
        guard let token, !token.isEmpty else { try? fm.removeItem(at: url); return }
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else { return }
        let placed = fm.fileExists(atPath: url.path) ? (try? fm.replaceItemAt(url, withItemAt: tmp)) != nil : (try? fm.moveItem(at: tmp, to: url)) != nil
        if !placed { try? fm.removeItem(at: tmp) }
    }
}

/// A keychain item of this device only, for the iPhone app, whose signature stays the same across its updates.
public struct NextendoKeychainTokenStore: NextendoTokenStore {
    public let service: String

    public init(service: String) { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "refresh_token"]
    }

    public func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ token: String?) {
        SecItemDelete(query as CFDictionary)
        guard let token, !token.isEmpty else { return }
        var q = query
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

public enum NextendoStores {
    /// Keeps nothing.
    public static let none: NextendoTokenStore = NothingStore()

    private struct NothingStore: NextendoTokenStore {
        func load() -> String? { nil }
        func save(_ token: String?) {}
    }

    /// The app's own for `server`: a file in its folder on the Mac, a keychain item on iPhone and iPad, named by the bundle identifier
    /// and the server, so a server never sees another one's token.
    public static func platformDefault(for server: NextendoServer, bundle: Bundle = .main) -> NextendoTokenStore {
        #if os(macOS)
        return NextendoFileTokenStore(url: appFolder(bundle: bundle).appendingPathComponent("\(server.key).session"))
        #else
        return NextendoKeychainTokenStore(service: "\(bundle.bundleIdentifier ?? "NextendoKit").online.\(server.key)")
        #endif
    }

    /// The app's folder for the online features' files: Application Support/<bundle identifier> on the Mac, the app's Documents on
    /// iPhone and iPad (the Files app shows it).
    public static func appFolder(bundle: Bundle = .main) -> URL {
        #if os(macOS)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent(bundle.bundleIdentifier ?? "NextendoKit")
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
    }
}
