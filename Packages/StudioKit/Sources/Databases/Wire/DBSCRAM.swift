import CommonCrypto
import CryptoKit
import Foundation

/// SCRAM (RFC 5802, RFC 7677) on the client's side, for PostgreSQL's SCRAM-SHA-256 and MongoDB's SCRAM-SHA-1 and
/// SCRAM-SHA-256: the first message, the proof for the server's challenge, and a check of the server's signature.
struct DBSCRAM {
    enum Hash { case sha1, sha256 }

    let hash: Hash
    let user: String
    let password: String
    let nonce: String
    private(set) var serverSignature: Data?

    init(hash: Hash, user: String, password: String, nonce: String = DBSCRAM.randomNonce()) {
        self.hash = hash
        self.user = user
        self.password = password
        self.nonce = nonce
    }

    static func randomNonce() -> String {
        Data((0..<24).map { _ in UInt8.random(in: 0...255) }).base64EncodedString().replacingOccurrences(of: ",", with: "")
    }

    var bare: String {
        let name = user.replacingOccurrences(of: "=", with: "=3D").replacingOccurrences(of: ",", with: "=2C")
        return "n=\(name),r=\(nonce)"
    }

    var first: String { "n,," + bare }

    /// The client's final message for the server's first one.
    mutating func final(for serverFirst: String) throws -> String {
        let fields = Self.fields(serverFirst)
        guard let serverNonce = fields["r"], serverNonce.hasPrefix(nonce),
              let saltText = fields["s"], let salt = Data(base64Encoded: saltText),
              let iterations = fields["i"].flatMap(UInt32.init), iterations > 0
        else { throw SQLFailure("The server's SCRAM challenge isn't readable.") }
        let withoutProof = "c=biws,r=\(serverNonce)"
        let salted = try pbkdf2(salt: salt, iterations: iterations)
        let clientKey = hmac(salted, Data("Client Key".utf8))
        let storedKey = digest(clientKey)
        let message = Data("\(bare),\(serverFirst),\(withoutProof)".utf8)
        let proof = Data(zip(clientKey, hmac(storedKey, message)).map { $0 ^ $1 })
        serverSignature = hmac(hmac(salted, Data("Server Key".utf8)), message)
        return "\(withoutProof),p=\(proof.base64EncodedString())"
    }

    /// Whether the server proved it knows the password too.
    func verify(_ serverFinal: String) -> Bool {
        guard let value = Self.fields(serverFinal)["v"], let signature = Data(base64Encoded: value) else { return false }
        return signature == serverSignature
    }

    static func fields(_ message: String) -> [String: String] {
        var fields: [String: String] = [:]
        for part in message.split(separator: ",") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            fields[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        return fields
    }

    private func pbkdf2(salt: Data, iterations: UInt32) throws -> Data {
        let length = hash == .sha1 ? 20 : 32
        var output = [UInt8](repeating: 0, count: length)
        let passwordBytes = Array(password.utf8).map { Int8(bitPattern: $0) }
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, passwordBytes.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(hash == .sha1 ? kCCPRFHmacAlgSHA1 : kCCPRFHmacAlgSHA256),
                iterations, &output, length
            )
        }
        guard status == kCCSuccess else { throw SQLFailure("PBKDF2 failed (\(status)).") }
        return Data(output)
    }

    private func hmac(_ key: Data, _ message: Data) -> Data {
        let key = SymmetricKey(data: key)
        return switch hash {
        case .sha1: Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
        }
    }

    private func digest(_ data: Data) -> Data {
        switch hash {
        case .sha1: Data(Insecure.SHA1.hash(data: data))
        case .sha256: Data(SHA256.hash(data: data))
        }
    }
}
