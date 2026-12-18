import Foundation
import Security
import Synchronization

// Ported from Siri+ (SiriPlus/Services/KeychainStore.swift).

public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        guard case .unexpectedStatus(let status) = self else { return nil }
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
        return "Keychain: \(message)."
    }
}

/// A secret, such as a provider's API key, kept by AI Studio in the login keychain.
///
/// AI Studio's own secrets all live in one keychain item, cached for reads and refreshed on writes: macOS asks
/// for access per item, and again after each new build of an app signed without a team, so a dozen items
/// asked a dozen times — and again on every read when only "Allow" was chosen. A secret saved before as an
/// item of its own moves into that one the first time it's read. Other services are items of their own.
public struct KeychainSecret: Sendable {
    public static let defaultService = "tech.ai-da.studio"
    public var service: String
    public var account: String

    public init(service: String = KeychainSecret.defaultService, account: String) {
        self.service = service
        self.account = account
    }

    public func read() throws -> String? {
        service == Self.defaultService ? try SecretStore.shared.read(account) : try KeychainItem(service: service, account: account).read()
    }

    public func save(_ value: String) throws {
        if service == Self.defaultService { try SecretStore.shared.save(value, as: account) } else { try KeychainItem(service: service, account: account).save(value) }
    }

    public func delete() throws {
        if service == Self.defaultService { try SecretStore.shared.delete(account) } else { try KeychainItem(service: service, account: account).delete() }
    }
    /// Whether it's saved, without waiting on the keychain: nil until AI Studio's secrets are read this launch (see
    /// `preload()`), or while they are being read or written. For views, which run on the main thread: a keychain that
    /// asks first — after each new build — would otherwise hold the whole window until it's answered.
    public var isSavedIfKnown: Bool? {
        service == Self.defaultService ? SecretStore.shared.savedIfKnown(account) : nil
    }

    /// Reads AI Studio's secrets now, off the main thread, so that `isSavedIfKnown` knows them. Blocks while the
    /// keychain asks; call it from a background task at launch.
    public static func preload() {
        SecretStore.shared.preload()
    }

    /// Keeps AI Studio's secrets in memory only, from now until it quits, starting with these: the keychain isn't
    /// read or written. For the demo and test copies, whose new builds would otherwise make macOS ask for access.
    public static func keepInMemory(_ secrets: [String: String]) {
        SecretStore.shared.keepInMemory(secrets)
    }
}

/// AI Studio's secrets as one keychain item holding them all, by account, as JSON.
final class SecretStore: Sendable {
    static let shared = SecretStore()
    /// The item that holds them.
    static let account = "ai-studio.secrets"

    private struct State {
        /// Nil until read this launch.
        var secrets: [String: String]?
        /// Accounts whose item of their own was looked for already.
        var looked: Set<String> = []
        /// Kept in memory only: the keychain isn't touched.
        var inMemory = false
    }

    private let state = Mutex(State())
    /// AI Studio's items in the keychain; memory in tests.
    private let items: any SecretItems

    init(items: any SecretItems = KeychainItems(service: KeychainSecret.defaultService)) {
        self.items = items
    }

    func read(_ account: String) throws -> String? {
        try state.withLock { state in
            if let value = try loaded(&state)[account] { return value }
            guard !state.inMemory, !state.looked.contains(account) else { return nil }
            // Saved by an earlier version as an item of its own: moved in, read from here from now on. Looked for
            // once only when the keychain answered: access refused this time is asked for again on the next read.
            let own = try items.read(account)
            guard let value = own else {
                state.looked.insert(account)
                return nil
            }
            try change(&state) { if $0[account] == nil { $0[account] = value } }
            state.looked.insert(account)
            return state.secrets?[account]
        }
    }

    func savedIfKnown(_ account: String) -> Bool? {
        state.withLockIfAvailable { state -> Bool? in
            guard let secrets = state.secrets else { return nil }
            return secrets[account]?.isEmpty == false
        } ?? nil
    }

    func preload() {
        _ = try? state.withLock { try loaded(&$0) }
    }

    func keepInMemory(_ secrets: [String: String]) {
        state.withLock { state in
            state.inMemory = true
            state.secrets = secrets
        }
    }

    func save(_ value: String, as account: String) throws {
        try state.withLock { state in
            try change(&state) { $0[account] = value }
            state.looked.insert(account)
        }
    }

    func delete(_ account: String) throws {
        try state.withLock { state in
            try change(&state) { $0[account] = nil }
            state.looked.insert(account)
            // An item of its own from an earlier version goes too, or it would come back on the next launch.
            if !state.inMemory { try items.delete(account) }
        }
    }

    private func loaded(_ state: inout State) throws -> [String: String] {
        if let secrets = state.secrets { return secrets }
        let secrets = try stored()
        state.secrets = secrets
        return secrets
    }

    private func stored() throws -> [String: String] {
        guard let json = try items.read(Self.account) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
    }

    /// The app and its helper processes share one item. Serialize the entire read/modify/write.
    private func change(_ state: inout State, _ apply: (inout [String: String]) -> Void) throws {
        if state.inMemory {
            var memory = state.secrets ?? [:]
            apply(&memory)
            state.secrets = memory
            return
        }
        let lock = URL.applicationSupportDirectory.appending(path: "AI Studio")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        let fd = open(lock.appending(path: ".secrets.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let before = try stored()
        var secrets = before
        apply(&secrets)
        if secrets != before {
            let data = try JSONEncoder().encode(secrets)
            try items.save(String(decoding: data, as: UTF8.self), as: Self.account)
        }
        state.secrets = secrets
    }
}

/// Generic passwords of one service, by account: the login keychain's, or memory's in tests.
protocol SecretItems: Sendable {
    func read(_ account: String) throws -> String?
    func save(_ value: String, as account: String) throws
    func delete(_ account: String) throws
}

/// A service's generic passwords in the login keychain.
struct KeychainItems: SecretItems {
    let service: String

    func read(_ account: String) throws -> String? { try KeychainItem(service: service, account: account).read() }
    func save(_ value: String, as account: String) throws { try KeychainItem(service: service, account: account).save(value) }
    func delete(_ account: String) throws { try KeychainItem(service: service, account: account).delete() }
}

/// One generic password in the login keychain.
struct KeychainItem: Sendable {
    let service: String
    let account: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw KeychainError.unexpectedStatus(errSecDecode) }
        return value
    }

    func save(_ value: String) throws {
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

    func delete() throws {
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

public extension SecretVault {
    /// Keep the previous credential until the related settings have been committed.
    func replacing(_ account: String, with value: String?, commit: () throws -> Void) throws {
        let old = try read(account)
        guard old != value else { return try commit() }
        func write(_ item: String?) throws {
            if let item { try save(item, as: account) } else { try delete(account) }
        }
        try write(value)
        do { try commit() } catch {
            try write(old)
            throw error
        }
    }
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
