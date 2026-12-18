import Foundation
@testable import Secrets
import Synchronization
import Testing

/// Generic passwords in memory, counting what reaches them: each touch of the real keychain may make macOS ask.
private final class Items: SecretItems {
    private let state = Mutex<(items: [String: String], reads: Int, writes: Int, failing: Bool)>(([:], 0, 0, false))

    init(_ items: [String: String] = [:]) { state.withLock { $0.items = items } }

    func read(_ account: String) throws -> String? {
        try state.withLock { state in
            if state.failing { throw KeychainError.unexpectedStatus(errSecAuthFailed) }
            state.reads += 1
            return state.items[account]
        }
    }

    func save(_ value: String, as account: String) throws { state.withLock { $0.writes += 1; $0.items[account] = value } }
    func delete(_ account: String) throws { _ = state.withLock { $0.items.removeValue(forKey: account) } }

    var items: [String: String] { state.withLock(\.items) }
    var reads: Int { state.withLock(\.reads) }
    var writes: Int { state.withLock(\.writes) }
    func fail(_ failing: Bool) { state.withLock { $0.failing = failing } }

    /// The secrets as the one item holds them.
    var kept: [String: String] {
        guard let json = items[SecretStore.account] else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
    }
}

@Suite struct SecretStoreTests {
    @Test func secretsLiveInOneItemReadOnce() throws {
        let items = Items()
        let store = SecretStore(items: items)
        #expect(store.savedIfKnown("openai") == nil, "unknown until read")
        try store.save("sk-1", as: "openai")
        try store.save("gh-1", as: "github")
        #expect(items.kept == ["openai": "sk-1", "github": "gh-1"])
        #expect(Set(items.items.keys) == [SecretStore.account], "no item of their own")
        let reads = items.reads
        #expect(try store.read("openai") == "sk-1")
        #expect(try store.read("github") == "gh-1")
        #expect(items.reads == reads, "read from memory, not the keychain")
        #expect(store.savedIfKnown("openai") == true && store.savedIfKnown("nothing") == false)
    }

    @Test func secretsKeptInMemoryNeverTouchTheKeychain() throws {
        let items = Items([SecretStore.account: #"{"openai":"sk-real"}"#, "github": "gh-old"])
        let store = SecretStore(items: items)
        store.keepInMemory(["deepseek": "sk-demo"])
        #expect(try store.read("deepseek") == "sk-demo")
        #expect(try store.read("openai") == nil && store.read("github") == nil)
        try store.save("sk-2", as: "openai")
        #expect(try store.read("openai") == "sk-2")
        try store.delete("github")
        #expect(items.reads == 0 && items.writes == 0)
        #expect(items.kept == ["openai": "sk-real"] && items.items["github"] == "gh-old")
    }

    @Test func theItemIsWrittenOnlyWhenSomethingChanges() throws {
        let items = Items()
        let store = SecretStore(items: items)
        try store.save("sk-1", as: "openai")
        try store.save("sk-1", as: "openai")
        #expect(items.writes == 1)
        try store.delete("absent")
        #expect(items.writes == 1)
        try store.save("sk-2", as: "openai")
        #expect(items.writes == 2 && items.kept == ["openai": "sk-2"])
    }

    @Test func anEarlierVersionsOwnItemMovesIn() throws {
        let items = Items(["openai": "sk-old"])
        let store = SecretStore(items: items)
        #expect(try store.read("openai") == "sk-old")
        #expect(items.kept == ["openai": "sk-old"])
        // Deleting it removes the old item as well, or it would come back on the next launch.
        try store.delete("openai")
        #expect(items.items["openai"] == nil && items.kept.isEmpty)
        #expect(try SecretStore(items: items).read("openai") == nil)
    }

    @Test func anAccountWithoutAnItemIsLookedForOnce() throws {
        let items = Items()
        let store = SecretStore(items: items)
        #expect(try store.read("absent") == nil)
        let reads = items.reads
        #expect(try store.read("absent") == nil)
        #expect(items.reads == reads)
    }

    @Test func aKeychainThatRefusesIsAskedAgainNextTime() throws {
        let items = Items([SecretStore.account: #"{"openai":"sk-1"}"#])
        items.fail(true)
        let store = SecretStore(items: items)
        #expect(throws: KeychainError.self) { try store.read("openai") }
        #expect(store.savedIfKnown("openai") == nil)
        items.fail(false)
        #expect(try store.read("openai") == "sk-1")
    }

    @Test func aDamagedItemCannotBeOverwritten() throws {
        let items = Items([SecretStore.account: "not json"])
        let store = SecretStore(items: items)
        #expect(throws: DecodingError.self) { try store.read("openai") }
        #expect(throws: DecodingError.self) { try store.save("new", as: "other") }
        #expect(throws: DecodingError.self) { try store.delete("openai") }
        #expect(items.writes == 0)
    }

    @Test func separateStoresMergeChanges() async throws {
        let items = Items()
        let stores = (0..<12).map { _ in SecretStore(items: items) }
        for store in stores { store.preload() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, store) in stores.enumerated() {
                group.addTask { try store.save("test", as: String(index)) }
            }
            try await group.waitForAll()
        }
        #expect(items.kept.count == stores.count)
        try stores[0].delete("1")
        try stores[1].save("changed", as: "0")
        #expect(items.kept["1"] == nil)
    }

    @Test func memoryVaultKeepsWhatItIsGiven() throws {
        let vault = MemoryVault()
        try vault.save("v", as: "a")
        #expect(try vault.read("a") == "v" && vault.accounts == ["a"])
        try vault.delete("a")
        #expect(try vault.read("a") == nil && vault.accounts.isEmpty)
    }
}

@Test func failedSettingsCommitRestoresOldPassword() throws {
    let vault = MemoryVault()
    try vault.save("old", as: "host")
    #expect(throws: CocoaError.self) {
        try vault.replacing("host", with: "new") { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(try vault.read("host") == "old")
    #expect(throws: CocoaError.self) {
        try vault.replacing("newHost", with: "new") { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(try vault.read("newHost") == nil)
}
