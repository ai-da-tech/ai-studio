import Foundation
import Security
import Testing
@testable import Secrets

/// Client certificates as servers hand them out, made with the system's openssl: each becomes an identity in
/// memory whose certificate is the one in the file, its key the one that signs for it.
struct ClientIdentityTests {
    static func openssl(_ arguments: String..., in folder: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "openssl \(arguments.joined(separator: " "))")
    }

    static func folder() throws -> String {
        let folder = NSTemporaryDirectory() + "ais-identity-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    static func read(_ folder: String, _ name: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name)) }

    /// The identity's certificate is the file's first, and its key signs what the certificate's public key verifies.
    static func check(_ client: ClientIdentity, certificate pem: Data) throws {
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(client.identity, &certificate)
        let expected = try #require(ClientIdentity.certificates(pem: pem).first)
        #expect(certificate.map { SecCertificateCopyData($0) as Data } == SecCertificateCopyData(expected) as Data)
        var key: SecKey?
        SecIdentityCopyPrivateKey(client.identity, &key)
        let privateKey = try #require(key)
        let publicKey = try #require(SecCertificateCopyKey(expected))
        let algorithm: SecKeyAlgorithm = SecKeyIsAlgorithmSupported(privateKey, .sign, .rsaSignatureMessagePKCS1v15SHA256)
            ? .rsaSignatureMessagePKCS1v15SHA256 : .ecdsaSignatureMessageX962SHA256
        let message = Data("ai-studio".utf8)
        let signature = try #require(SecKeyCreateSignature(privateKey, algorithm, message as CFData, nil))
        #expect(SecKeyVerifySignature(publicKey, algorithm, message as CFData, signature, nil))
    }

    @Test func rsaKeysAsPKCS8AndPKCS1() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Self.openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "cert.pem", "-days", "2", "-subj", "/CN=client", in: folder)
        try Self.openssl("rsa", "-in", "key.pem", "-out", "rsa.pem", in: folder)
        let certificate = try Self.read(folder, "cert.pem")
        #expect(String(decoding: try Self.read(folder, "rsa.pem"), as: UTF8.self).contains("BEGIN RSA PRIVATE KEY"))
        for name in ["key.pem", "rsa.pem"] {
            try Self.check(try ClientIdentity.pem(certificate: certificate, key: Self.read(folder, name)), certificate: certificate)
        }
        // The key in the certificate's own file.
        let both = certificate + (try Self.read(folder, "key.pem"))
        try Self.check(try ClientIdentity.pem(certificate: both, key: nil), certificate: certificate)
    }

    @Test func ecKeyWithItsParameters() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Self.openssl("ecparam", "-name", "prime256v1", "-genkey", "-out", "ec.pem", in: folder)
        try Self.openssl("req", "-x509", "-new", "-key", "ec.pem", "-out", "cert.pem", "-days", "2", "-subj", "/CN=client", in: folder)
        let certificate = try Self.read(folder, "cert.pem")
        #expect(String(decoding: try Self.read(folder, "ec.pem"), as: UTF8.self).contains("BEGIN EC PRIVATE KEY"))
        try Self.check(try ClientIdentity.pem(certificate: certificate, key: Self.read(folder, "ec.pem")), certificate: certificate)
    }

    @Test func encryptedKeyAndPKCS12() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Self.openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "cert.pem", "-days", "2", "-subj", "/CN=client", in: folder)
        try Self.openssl("pkcs8", "-topk8", "-v2", "aes-256-cbc", "-in", "key.pem", "-out", "encrypted.pem", "-passout", "pass:key-pw", in: folder)
        try Self.openssl("pkcs12", "-export", "-in", "cert.pem", "-inkey", "key.pem", "-out", "client.p12", "-passout", "pass:p12-pw", in: folder)
        let certificate = try Self.read(folder, "cert.pem")
        let encrypted = try Self.read(folder, "encrypted.pem")
        try Self.check(try ClientIdentity.pem(certificate: certificate, key: encrypted, password: "key-pw"), certificate: certificate)
        #expect(throws: ClientIdentity.Failure.self) { try ClientIdentity.pem(certificate: certificate, key: encrypted, password: "wrong") }
        #expect(throws: ClientIdentity.Failure.self) { try ClientIdentity.pem(certificate: certificate, key: encrypted) }
        try Self.check(try ClientIdentity.pkcs12(Self.read(folder, "client.p12"), password: "p12-pw"), certificate: certificate)
        #expect(throws: ClientIdentity.Failure.self) { try ClientIdentity.pkcs12(Self.read(folder, "client.p12"), password: "nope") }
    }
}
