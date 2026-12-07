import CommonCrypto
import CryptoKit
import Foundation

/// SCRAM-SHA-256 and SCRAM-SHA-512 (RFC 5802) on the client's side: the first message, then the proof for the
/// server's challenge, then a check of the server's signature.
struct KafkaSCRAM {
    enum Hash { case sha256, sha512 }

    let hash: Hash
    let user: String
    let password: String
    let nonce: String
    private(set) var serverSignature: Data?

    init(hash: Hash, user: String, password: String, nonce: String = KafkaSCRAM.randomNonce()) {
        self.hash = hash
        self.user = user
        self.password = password
        self.nonce = nonce
    }

    static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: ",", with: "")
    }

    private var bare: String {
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
        else { throw KafkaWireError(message: "Kafka's SCRAM challenge isn't readable.") }
        let withoutProof = "c=biws,r=\(serverNonce)"
        let salted = try pbkdf2(salt: salt, iterations: iterations)
        let clientKey = hmac(salted, "Client Key")
        let storedKey = digest(clientKey)
        let message = Data("\(bare),\(serverFirst),\(withoutProof)".utf8)
        let signature = hmac(storedKey, message)
        let proof = Data(zip(clientKey, signature).map { $0 ^ $1 })
        serverSignature = hmac(hmac(salted, "Server Key"), message)
        return "\(withoutProof),p=\(proof.base64EncodedString())"
    }

    /// Whether the server proved it knows the password too.
    func verify(_ serverFinal: String) -> Bool {
        let fields = Self.fields(serverFinal)
        guard let value = fields["v"], let signature = Data(base64Encoded: value) else { return false }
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
        let length = hash == .sha256 ? 32 : 64
        var output = [UInt8](repeating: 0, count: length)
        let passwordBytes = Array(password.utf8).map { Int8(bitPattern: $0) }
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, passwordBytes.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(hash == .sha256 ? kCCPRFHmacAlgSHA256 : kCCPRFHmacAlgSHA512),
                iterations, &output, length
            )
        }
        guard status == kCCSuccess else { throw KafkaWireError(message: "PBKDF2 failed (\(status)).") }
        return Data(output)
    }

    private func hmac(_ key: Data, _ text: String) -> Data { hmac(key, Data(text.utf8)) }

    private func hmac(_ key: Data, _ message: Data) -> Data {
        let key = SymmetricKey(data: key)
        return switch hash {
        case .sha256: Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: Data(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
    }

    private func digest(_ data: Data) -> Data {
        switch hash {
        case .sha256: Data(SHA256.hash(data: data))
        case .sha512: Data(SHA512.hash(data: data))
        }
    }
}
