import Foundation
import Security

// Ported from Siri+ (SiriPlus/Services/KeychainStore.swift).

public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        guard case .unexpectedStatus(let status) = self else { return nil }
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
        return "Keychain: \(message)."
    }
}

/// A secret, such as a provider's API key, kept as a generic password in the login keychain.
public struct KeychainSecret: Sendable {
    public var service: String
    public var account: String

    public init(service: String = "tech.ai-da.studio", account: String) {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ value: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

/// Where secrets are kept by name: the login keychain in the app, memory in tests.
public protocol SecretVault: Sendable {
    func read(_ account: String) throws -> String?
    func save(_ value: String, as account: String) throws
    func delete(_ account: String) throws
}

/// Secrets as generic passwords of AI Studio's keychain service.
public struct KeychainVault: SecretVault {
    public init() {}

    public func read(_ account: String) throws -> String? { try KeychainSecret(account: account).read() }
    public func save(_ value: String, as account: String) throws { try KeychainSecret(account: account).save(value) }
    public func delete(_ account: String) throws { try KeychainSecret(account: account).delete() }
}

/// Secrets in memory: for tests, previews and databases that live in memory.
public final class MemoryVault: SecretVault, @unchecked Sendable {
    private var secrets: [String: String] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ account: String) throws -> String? { lock.withLock { secrets[account] } }
    public func save(_ value: String, as account: String) throws { lock.withLock { secrets[account] = value } }
    public func delete(_ account: String) throws { _ = lock.withLock { secrets.removeValue(forKey: account) } }

    /// Every account held, for tests.
    public var accounts: Set<String> { lock.withLock { Set(secrets.keys) } }
}
