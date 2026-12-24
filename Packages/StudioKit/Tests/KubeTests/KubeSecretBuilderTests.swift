import Foundation
import Testing
@testable import Kube

/// A self-signed certificate and its key from the system's openssl, in a folder of their own.
private func pair(_ algorithm: [String], name: String) throws -> (certificate: String, key: String) {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tls-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/openssl")
    process.arguments = ["req", "-x509", "-nodes", "-days", "30", "-subj", "/CN=\(name)"] + algorithm
        + ["-keyout", folder.appending(path: "key.pem").path(percentEncoded: false), "-out", folder.appending(path: "cert.pem").path(percentEncoded: false)]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return (try String(contentsOf: folder.appending(path: "cert.pem"), encoding: .utf8), try String(contentsOf: folder.appending(path: "key.pem"), encoding: .utf8))
}

@Test func certificatesAreCheckedAgainstTheirKeys() throws {
    let rsa = try pair(["-newkey", "rsa:2048"], name: "shop.example")
    let preview = KubeSecretBuilder.checkTLS(certificate: rsa.certificate)
    #expect(preview.problem == nil && !preview.isGood)
    #expect(preview.issuer == "shop.example")
    #expect(preview.fingerprint?.split(separator: ":").count == 32)
    let start = try #require(preview.validFrom)
    #expect(KubeSecretBuilder.checkTLS(certificate: rsa.certificate, key: rsa.key, now: start.addingTimeInterval(-1)).problem != nil)
    let check = KubeSecretBuilder.checkTLS(certificate: rsa.certificate, key: rsa.key)
    #expect(check.isGood && check.subject == "shop.example" && check.validUntil != nil)
    #expect(check.fingerprint == preview.fingerprint)
    let ec = try pair(["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-pkeyopt", "ec_param_enc:named_curve"], name: "ec.example")
    #expect(KubeSecretBuilder.checkTLS(certificate: ec.certificate, key: ec.key).isGood)
    #expect(KubeSecretBuilder.checkTLS(certificate: rsa.certificate, key: ec.key).problem != nil)
    let later = Date.now.addingTimeInterval(60 * 86_400)
    #expect(KubeSecretBuilder.checkTLS(certificate: rsa.certificate, key: rsa.key, now: later).problem?.contains("expired") == true)
    #expect(KubeSecretBuilder.checkTLS(certificate: "nothing", key: rsa.key).problem != nil)
}

@Test func dotEnvFilesAreRead() {
    let text = "# settings\nexport MODE=live\nNAME = 'a # b'\nNOTE=\"line\\nnext \\\"q\\\"\" # said\nLONG=\"one\ntwo\"\nPLAIN=x # comment\nbad line\nMODE=test\n"
    let read = KubeSecretBuilder.dotEnv(text)
    #expect(read.map(\.0) == ["MODE", "NAME", "NOTE", "LONG", "PLAIN"])
    #expect(read.map(\.1) == ["test", "a # b", "line\nnext \"q\"", "one\ntwo", "x"])
}

@Test func objectsAreWrittenForApply() throws {
    let pull = KubeSecretBuilder.registrySecret(name: "pull", namespace: "shop", server: "ghcr.io", username: "me", password: "p@ss", email: nil)
    let manifest = try KubeManifest(pull)
    #expect(manifest.documents.first?.title == "Secret pull (shop)")
    #expect(pull.contains("kubernetes.io/dockerconfigjson") && !pull.contains("p@ss"))
    let config = KubeSecretBuilder.dataObject(secret: false, name: "files", namespace: "shop", entries: [("a.txt", Data("hi\n".utf8)), ("b.bin", Data([0, 1, 2]))])
    #expect(config.contains("binaryData:") && config.contains("b.bin: AAEC") && config.contains("a.txt"))
    #expect(KubeSecretBuilder.key(forFile: "my file (1).txt") == "my_file__1_.txt")
    #expect(KubeSecretBuilder.isName("web-tls") && !KubeSecretBuilder.isName("Web_TLS"))
}

/// The objects applied on the test k3s (scripts/test-kubernetes): `STUDIO_K3S_LIVE=1` with it up.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_K3S_LIVE"] != nil))
func secretsAreMadeOnTheTestCluster() async throws {
    let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ai-studio/test-k3s/kubeconfig").path(percentEncoded: false)
    let client = try KubeClient(try #require(try await KubeConfig.load(path: path).contexts.first { $0.name == "ai-studio-test" }))
    let suffix = UUID().uuidString.prefix(5).lowercased()
    let rsa = try pair(["-newkey", "rsa:2048"], name: "shop.example")
    let texts = [
        KubeSecretBuilder.registrySecret(name: "pull-\(suffix)", namespace: "shop", server: "ghcr.io", username: "me", password: "secret", email: "me@example.com"),
        KubeSecretBuilder.tlsSecret(name: "tls-\(suffix)", namespace: "shop", certificate: rsa.certificate, key: rsa.key),
        KubeSecretBuilder.dataObject(secret: false, name: "env-\(suffix)", namespace: "shop", entries: KubeSecretBuilder.dotEnv("A=1\nB=two\n").map { ($0.0, Data($0.1.utf8)) }),
    ]
    for text in texts {
        let applied = try await client.apply(try KubeManifest(text), namespace: "shop", dryRun: false)
        #expect(applied.count == 1 && applied[0].before == nil)
    }
    let tls = try await client.get(KubeKind.secrets.path(of: "tls-\(suffix)", namespace: "shop"))
    #expect(tls["type"]?.string == "kubernetes.io/tls")
    let env = try await client.get(KubeKind.configMaps.path(of: "env-\(suffix)", namespace: "shop"))
    #expect(env.at("data", "B")?.string == "two")
    try await client.delete(.secrets, name: "pull-\(suffix)", namespace: "shop")
    try await client.delete(.secrets, name: "tls-\(suffix)", namespace: "shop")
    try await client.delete(.configMaps, name: "env-\(suffix)", namespace: "shop")
}

/// OpenSSL writes a P-256 private value starting with a zero byte in 31 bytes; such a key still matches its certificate.
@Test func aShortECPrivateValueIsReadPadded() throws {
    let pem = """
    -----BEGIN EC PRIVATE KEY-----
    MHYCAQEEHyZtlcCt6jk0JL7b81UR+1qOdpp6id7mKbkGYPLnU+6gCgYIKoZIzj0D
    AQehRANCAAS4vRa2/llM99v6W3p1r3ObgNuW6jev4x0kWV80A7v33ZAVKQdzP9Fn
    o5hyA1PLEOL0AhvPmRpEK+P3I3fC3rXB
    -----END EC PRIVATE KEY-----
    """
    let der = try #require(KubeSecretBuilder.pemBlocks(pem, label: "EC PRIVATE KEY").first)
    #expect(KubeSecretBuilder.ecPrivateScalar(der)?.count == 31)
    let publicKey = try #require(KubeSecretBuilder.publicKey(ofPrivateKey: pem))
    // The public key the file itself carries, after its BIT STRING header.
    #expect(publicKey == Data([UInt8](der).suffix(65)))
}
