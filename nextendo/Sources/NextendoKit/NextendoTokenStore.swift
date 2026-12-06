import Foundation
import Security

public protocol NextendoTokenStore: Sendable {
    func load() -> String?
    func save(_ token: String?)
}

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
    public static let none: NextendoTokenStore = NothingStore()

    private struct NothingStore: NextendoTokenStore {
        func load() -> String? { nil }
        func save(_ token: String?) {}
    }

    public static func platformDefault(for server: NextendoServer, bundle: Bundle = .main) -> NextendoTokenStore {
        #if os(macOS)
        return NextendoFileTokenStore(url: appFolder(bundle: bundle).appendingPathComponent("\(server.key).session"))
        #else
        return NextendoKeychainTokenStore(service: "\(bundle.bundleIdentifier ?? "NextendoKit").online.\(server.key)")
        #endif
    }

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
