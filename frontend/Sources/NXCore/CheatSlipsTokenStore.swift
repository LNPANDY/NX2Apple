import Foundation
import Security

/// Errors raised when persisting or removing the CheatSlips API token.
package enum CheatSlipsTokenStoreError: Error, LocalizedError, Equatable, Sendable {
    case emptyToken
    case keychainFailure(OSStatus)

    package var errorDescription: String? {
        switch self {
        case .emptyToken:
            return "API token cannot be empty"
        case .keychainFailure(let status):
            return "Keychain operation failed (OSStatus \(status))"
        }
    }
}

/// Secure persistence abstraction for the user's CheatSlips API token.
/// Unit tests must inject `InMemoryCheatSlipsTokenStore` and never touch the system Keychain.
package protocol CheatSlipsTokenStore: Sendable {
    func loadToken() -> String?
    func saveToken(_ token: String) throws
    func clearToken() throws
}

package extension CheatSlipsTokenStore {
    var hasToken: Bool {
        guard let token = loadToken() else { return false }
        return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Production Keychain-backed store (`kSecClassGenericPassword`, service `"com.nx2apple.cheatslips"`, account `"api-token"`).
package struct KeychainCheatSlipsTokenStore: CheatSlipsTokenStore, Sendable {
    package static let service = "com.nx2apple.cheatslips"
    package static let account = "api-token"
    package static let shared = KeychainCheatSlipsTokenStore()

    package let service: String
    package let account: String

    package init(service: String = KeychainCheatSlipsTokenStore.service, account: String = KeychainCheatSlipsTokenStore.account) {
        self.service = service
        self.account = account
    }

    package func loadToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        let decoded = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    package func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CheatSlipsTokenStoreError.emptyToken
        }
        let data = Data(trimmed.utf8)
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw CheatSlipsTokenStoreError.keychainFailure(updateStatus)
        }
        var addQuery = matchQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
            guard retryStatus == errSecSuccess else {
                throw CheatSlipsTokenStoreError.keychainFailure(retryStatus)
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw CheatSlipsTokenStoreError.keychainFailure(addStatus)
        }
    }

    package func clearToken() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CheatSlipsTokenStoreError.keychainFailure(status)
        }
    }
}

/// Pure in-memory token store for unit tests and design gallery previews (never touches system Keychain).
package final class InMemoryCheatSlipsTokenStore: CheatSlipsTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    package init(initialToken: String? = nil) {
        let trimmed = initialToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    package func loadToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    package func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CheatSlipsTokenStoreError.emptyToken
        }
        lock.lock()
        self.token = trimmed
        lock.unlock()
    }

    package func clearToken() throws {
        lock.lock()
        self.token = nil
        lock.unlock()
    }
}
