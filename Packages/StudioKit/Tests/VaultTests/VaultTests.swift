import Foundation
import Testing
@testable import Vault

@Suite struct VaultTests {
    @Test func connectionComesFromTheServersSettings() throws {
        let oidc = try #require(VaultConnection.from(environment: ["VAULT_ADDR": "vault.example.com/", "VAULT_OIDC_ROLE": "default", "VAULT_NAMESPACE": "team"]))
        #expect(oidc.address == "https://vault.example.com" && oidc.auth == .oidc(mount: "oidc", role: "default") && oidc.namespace == "team")
        #expect(oidc.keychainAccount == "vault-token https://vault.example.com ns=team")
        #expect(!oidc.allowsWrites)
        let token = try #require(VaultConnection.from(environment: ["VAULT_ADDR": "http://127.0.0.1:8200", "VAULT_TOKEN": "t", "VAULT_ALLOW_WRITES": "true",
                                                                    "VAULT_AUTH_METHOD": "token"]))
        #expect(token.auth == .token && token.savedToken() == "t" && token.allowsWrites)
        #expect(VaultConnection.from(environment: ["VAULT_TOKEN": "t"]) == nil)
    }

    @Test func pathsAndFieldsRoundTrip() {
        #expect(VaultClient.path("secret/", "data", "team a/db?x") == "secret/data/team%20a/db%3Fx")
        #expect(VaultClient.path("kv/", "", "app/") == "kv/app")
        let fields = VaultClient.fields(["password": "p", "port": 5432, "hosts": ["a", "b"], "on": true])
        #expect(fields.map(\.key) == ["hosts", "on", "password", "port"])
        #expect(fields.first { $0.key == "port" } == VaultField(key: "port", value: "5432", isJSON: true))
        #expect(fields.first { $0.key == "hosts" }?.value == #"["a","b"]"#)
        let data = VaultClient.data(fields)
        #expect(data["port"] as? Int == 5432 && (data["hosts"] as? [String]) == ["a", "b"] && data["password"] as? String == "p")
        #expect(VaultClient.data([VaultField(key: "n", value: "not json", isJSON: true)])["n"] as? String == "not json")
    }

    @Test func callbackIsReadFromTheRequestLine() {
        #expect(VaultOIDC.callbackQuery("GET /oidc/callback?state=s1&code=c%2F2 HTTP/1.1") == ["state": "s1", "code": "c/2"])
        #expect(VaultOIDC.callbackQuery("GET /favicon.ico HTTP/1.1") == nil)
        #expect(VaultOIDC.callbackQuery("POST /oidc/callback HTTP/1.1") == nil)
    }

    @Test func listenerTakesTheBrowsersCallback() async throws {
        let listener = try VaultOIDC.CallbackListener(port: 18_251)
        defer { listener.stop() }
        let browser = Task {
            try await Task.sleep(for: .milliseconds(200))
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:18251/oidc/callback?state=abc&code=xyz")!)
            return String(decoding: data, as: UTF8.self)
        }
        let query = try await listener.wait(timeout: .seconds(10))
        #expect(query == ["state": "abc", "code": "xyz"])
        #expect(try await browser.value.contains("AI Studio"))
    }

    @Test func vaultsListOfErrorsIsTakenApart() {
        let error = VaultError(403, ["2 errors occurred:\n\t* permission denied\n\t* invalid token\n\n"])
        #expect(error.messages == ["permission denied", "invalid token"])
        #expect(error.isSignedOut)
        #expect(VaultError(403, ["1 error occurred:\n\t* permission denied\n\n"]).messages == ["permission denied"])
    }

    @Test func pemCertificatesAreRead() {
        // Not a real certificate's DER: nothing comes of it, and nothing crashes.
        #expect(VaultTransport.certificates(pem: "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n").isEmpty)
        #expect(VaultTransport.certificates(pem: "").isEmpty)
    }
}

/// The test Vault in dev mode (scripts/test-databases, `vault`): `STUDIO_VAULT_LIVE=1`. Secrets under ai-studio-test/,
/// a KV 1 mount, a policy and a token are made and removed here.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_VAULT_LIVE"] != nil))
func vaultIsReadAndWritten() async throws {
    var connection = VaultConnection(address: "http://127.0.0.1:18200")
    connection.token = "studio"
    let vault = VaultClient(connection)
    #expect(try await vault.tokenInfo().policies == ["root"])
    let mounts = try await vault.mounts()
    let secret = try #require(mounts.first { $0.path == "secret/" })
    #expect(secret.version == 2)

    let path = "ai-studio-test/app/db"
    try? await vault.deleteAll(secret, path)
    #expect(try await vault.write(secret, path, [VaultField(key: "user", value: "app"), VaultField(key: "port", value: "5432", isJSON: true)], cas: 0) == 1)
    #expect(try await vault.write(secret, path, [VaultField(key: "user", value: "app"), VaultField(key: "password", value: "s3cret")], cas: 1) == 2)
    await #expect(throws: VaultError.self) { try await vault.write(secret, path, [VaultField(key: "x", value: "y")], cas: 1) }
    #expect(try await vault.list(secret, "").contains("ai-studio-test/"))
    #expect(try await vault.list(secret, "ai-studio-test/") == ["app/"])
    #expect(try await vault.list(secret, "ai-studio-test/nothing/") == [])
    #expect(try await vault.read(secret, path, version: 1)?.fields == [VaultField(key: "port", value: "5432", isJSON: true), VaultField(key: "user", value: "app")])
    #expect(try await vault.read(secret, path)?.version == 2)
    #expect(try await vault.metadata(secret, path)?.versions.map(\.number) == [2, 1])

    try await vault.change(.delete, secret, path, versions: [2])
    let deleted = try await vault.read(secret, path)
    #expect(deleted?.fields == nil && deleted?.deleted != nil)
    try await vault.change(.undelete, secret, path, versions: [2])
    #expect(try await vault.read(secret, path)?.fields?.count == 2)
    try await vault.change(.destroy, secret, path, versions: [1])
    #expect(try await vault.metadata(secret, path)?.versions.first { $0.number == 1 }?.destroyed == true)
    #expect(try await vault.capabilities([VaultClient.dataPath(secret, path)]).values.first == ["root"])
    #expect(try await vault.search("app/d", in: [secret]).map(\.path) == [path])

    // A token that may only read ai-studio-test/ is turned away elsewhere.
    _ = try await vault.requestText("PUT", "sys/policies/acl/ai-studio-test", body: ["policy": """
        path "secret/data/ai-studio-test/*" { capabilities = ["read"] }
        path "secret/metadata/ai-studio-test/*" { capabilities = ["list", "read"] }
        """])
    let made = try await vault.requestText("POST", "auth/token/create", body: ["policies": ["ai-studio-test"], "ttl": "10m"])
    let answer = try JSONSerialization.jsonObject(with: Data(made.utf8)) as? [String: Any]
    let limitedToken = try #require((answer?["auth"] as? [String: Any])?["client_token"] as? String)
    let limited = VaultClient(connection, token: limitedToken)
    #expect(try await limited.read(secret, path)?.fields?.count == 2)
    #expect(try await limited.mounts().map(\.path).contains("secret/"))
    await #expect { try await limited.write(secret, path, [VaultField(key: "a", value: "b")]) } throws: { ($0 as? VaultError)?.isPermissionDenied == true }
    #expect(try await limited.capabilities([VaultClient.dataPath(secret, path)]).values.first == ["read"])
    try await limited.revoke()
    _ = try await vault.requestText("DELETE", "sys/policies/acl/ai-studio-test")
    try await vault.deleteAll(secret, path)
    #expect(try await vault.read(secret, path) == nil)

    // KV 1: no versions.
    _ = try await vault.requestText("POST", "sys/mounts/ai-studio-kv1", body: ["type": "kv", "options": ["version": "1"]])
    let kv1 = try #require(try await vault.mounts().first { $0.path == "ai-studio-kv1/" })
    #expect(kv1.version == 1)
    #expect(try await vault.write(kv1, "a/b", [VaultField(key: "k", value: "v")]) == nil)
    #expect(try await vault.list(kv1, "") == ["a/"])
    #expect(try await vault.read(kv1, "a/b")?.fields == [VaultField(key: "k", value: "v")])
    #expect(try await vault.metadata(kv1, "a/b") == nil)
    try await vault.deleteAll(kv1, "a/b")
    _ = try await vault.requestText("DELETE", "sys/mounts/ai-studio-kv1")
}
