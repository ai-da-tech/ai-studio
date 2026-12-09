import Foundation
import MCP
import Testing
@testable import StudioServers
@testable import Vault

@Test func generatedValuesFollowTheAlphabet() {
    #expect(VaultTools.generated(length: 40, alphabet: "hex").allSatisfy { "0123456789abcdef".contains($0) })
    #expect(VaultTools.generated(length: 12, alphabet: "").count == 12)
    #expect(VaultTools.generated(length: 32, alphabet: "") != VaultTools.generated(length: 32, alphabet: ""))
}

/// The Vault server's tools on the test Vault in dev mode (scripts/test-databases, `vault`): `STUDIO_VAULT_LIVE=1`.
/// No answer may carry a secret's value.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_VAULT_LIVE"] != nil))
func vaultToolsNeverTellValues() async throws {
    var connection = VaultConnection(address: "http://127.0.0.1:18200")
    connection.token = "studio"
    let client = VaultClient(connection)
    let secret = try #require(try await client.mounts().first { $0.name == "secret" })
    let path = "ai-studio-tools/app/db"
    try? await client.deleteAll(secret, path)
    try await client.write(secret, path, [VaultField(key: "user", value: "app"), VaultField(key: "password", value: "do-not-tell-9f3")])

    let readOnly = VaultTools(client: client, allowsWrites: false)
    #expect(!readOnly.tools.map(\.name).contains("vault_generate"))
    func text(_ tools: VaultTools, _ name: String, _ arguments: [String: Value]) async -> (String, Bool) {
        let result = await tools.call(name, arguments)
        guard case .text(let text, _, _) = result.content.first else { return ("", true) }
        return (text, result.isError == true)
    }
    let (described, failed) = await text(readOnly, "vault_describe", ["mount": "secret", "path": .string(path)])
    #expect(!failed && described.contains("password") && described.contains("\"current_version\" : 1"), "\(described)")
    #expect(!described.contains("do-not-tell") && !described.contains("\"app\""))
    #expect(await text(readOnly, "vault_search", ["text": "tools/app"]).0.contains("secret/" + path))
    #expect(await text(readOnly, "vault_list", ["mount": "secret/", "path": "ai-studio-tools"]).0.contains("app/"))
    #expect(await text(readOnly, "vault_generate", ["mount": "secret", "path": .string(path), "field": "token"]).1)
    #expect(await text(readOnly, "vault_describe", ["mount": "nope", "path": "x"]).0.contains("No KV mount nope"))

    let writing = VaultTools(client: client, allowsWrites: true)
    let (generated, generateFailed) = await text(writing, "vault_generate", ["mount": "secret", "path": .string(path), "field": "token", "length": 24, "alphabet": "hex"])
    #expect(!generateFailed && generated.contains("\"version\" : 2"), "\(generated)")
    let stored = try await client.read(secret, path)?.fields ?? []
    let token = try #require(stored.first { $0.key == "token" }?.value)
    #expect(token.count == 24 && !generated.contains(token))
    #expect(stored.first { $0.key == "password" }?.value == "do-not-tell-9f3")
    try await client.deleteAll(secret, path)

    let signedOut = VaultTools(client: VaultClient(VaultConnection(address: "http://127.0.0.1:18200"), token: "nope"), allowsWrites: false)
    let (refused, refusedFailed) = await text(signedOut, "vault_mounts", [:])
    #expect(refusedFailed && refused.contains("sign"), "\(refused)")
}
