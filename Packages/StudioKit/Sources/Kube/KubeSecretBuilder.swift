import CryptoKit
import Databases
import Foundation
import Security

/// Secrets and ConfigMaps made from what the user has — registry credentials, a certificate and its key, a .env
/// file, files — as the kuberneties extension's secret helpers make them; written as YAML for server-side apply.
public enum KubeSecretBuilder {
    public struct Registry: Sendable, Hashable, Identifiable {
        public let title: String
        public let server: String
        public var id: String { server }
    }

    public static let registries = [
        Registry(title: "Docker Hub", server: "https://index.docker.io/v1/"),
        Registry(title: "GitHub Container Registry", server: "ghcr.io"),
        Registry(title: "GitLab Container Registry", server: "registry.gitlab.com"),
        Registry(title: "Yandex Container Registry", server: "cr.yandex"),
        Registry(title: "Google Artifact Registry (europe)", server: "europe-docker.pkg.dev"),
        Registry(title: "Quay.io", server: "quay.io"),
    ]

    // MARK: Objects

    /// An image pull Secret (`kubernetes.io/dockerconfigjson`), as `kubectl create secret docker-registry` makes it.
    public static func registrySecret(name: String, namespace: String, server: String, username: String, password: String, email: String?) -> String {
        var entry: [JSONNode.Field] = [.init(key: "username", value: .string(username)), .init(key: "password", value: .string(password))]
        if let email, !email.isEmpty { entry.append(.init(key: "email", value: .string(email))) }
        entry.append(.init(key: "auth", value: .string(Data("\(username):\(password)".utf8).base64EncodedString())))
        let config = JSONNode.object([.init(key: "auths", value: .object([.init(key: server, value: .object(entry))]))]).json
        return object(kind: "Secret", name: name, namespace: namespace, type: "kubernetes.io/dockerconfigjson",
                      data: [(".dockerconfigjson", Data(config.utf8).base64EncodedString())])
    }

    /// A TLS Secret (`kubernetes.io/tls`) of a certificate chain and its key.
    public static func tlsSecret(name: String, namespace: String, certificate: String, key: String) -> String {
        object(kind: "Secret", name: name, namespace: namespace, type: "kubernetes.io/tls",
               data: [("tls.crt", Data(certificate.utf8).base64EncodedString()), ("tls.key", Data(key.utf8).base64EncodedString())])
    }

    /// A Secret of the entries (all as base64), or a ConfigMap (text as it is, anything else as binaryData).
    public static func dataObject(secret: Bool, name: String, namespace: String, entries: [(String, Data)]) -> String {
        if secret {
            return object(kind: "Secret", name: name, namespace: namespace, type: "Opaque", data: entries.map { ($0.0, $0.1.base64EncodedString()) })
        }
        var text: [(String, String)] = [], binary: [(String, String)] = []
        for (key, value) in entries {
            if !value.contains(0), let string = String(data: value, encoding: .utf8) { text.append((key, string)) } else { binary.append((key, value.base64EncodedString())) }
        }
        return object(kind: "ConfigMap", name: name, namespace: namespace, type: nil, data: text, binaryData: binary)
    }

    static func object(kind: String, name: String, namespace: String, type: String?, data: [(String, String)], binaryData: [(String, String)] = []) -> String {
        var fields: [JSONNode.Field] = [
            .init(key: "apiVersion", value: .string("v1")), .init(key: "kind", value: .string(kind)),
            .init(key: "metadata", value: .object([.init(key: "name", value: .string(name)), .init(key: "namespace", value: .string(namespace))])),
        ]
        if let type { fields.append(.init(key: "type", value: .string(type))) }
        fields.append(.init(key: "data", value: .object(data.map { .init(key: $0.0, value: .string($0.1)) })))
        if !binaryData.isEmpty { fields.append(.init(key: "binaryData", value: .object(binaryData.map { .init(key: $0.0, value: .string($0.1)) }))) }
        return KubeYAMLWriter.yaml(.object(fields))
    }

    /// A key a file's name makes: what Kubernetes doesn't allow in a key becomes `_`.
    public static func key(forFile name: String) -> String {
        String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) ? $0 : "_" })
    }

    /// Whether a name is one Kubernetes takes for an object or a namespace (DNS-1123).
    public static func isName(_ name: String) -> Bool {
        name.count <= 253 && name.wholeMatch(of: /[a-z0-9]([-a-z0-9.]*[a-z0-9])?/) != nil
    }

    // MARK: .env

    /// A .env file's variables in order: `KEY=value`, `export`, quotes (a quoted value may go on over lines; escapes
    /// in double quotes), comments.
    public static func dotEnv(_ text: String) -> [(String, String)] {
        var result: [(String, String)] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            defer { index += 1 }
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let match = line.wholeMatch(of: /(?:export\s+)?([A-Za-z_][A-Za-z0-9_.\-]*)\s*=\s*(.*)/) else { continue }
            let key = String(match.1)
            var value = String(match.2)
            if let quote = value.first, quote == "\"" || quote == "'" {
                var body = String(value.dropFirst())
                while closing(body, quote) == nil, index + 1 < lines.count {
                    index += 1
                    body += "\n" + lines[index]
                }
                if let end = closing(body, quote) { body = String(body[..<end]) }
                value = quote == "\"" ? unescape(body) : body
            } else if let comment = value.range(of: #"\s+#.*$"#, options: .regularExpression) {
                value = String(value[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces)
            } else {
                value = value.trimmingCharacters(in: .whitespaces)
            }
            if let existing = result.firstIndex(where: { $0.0 == key }) { result[existing].1 = value } else { result.append((key, value)) }
        }
        return result
    }

    /// Where an unescaped closing quote is.
    private static func closing(_ text: String, _ quote: Character) -> String.Index? {
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\", quote == "\"" { escaped = true; continue }
            if character == quote { return index }
        }
        return nil
    }

    private static func unescape(_ text: String) -> String {
        var result = ""
        var escaped = false
        for character in text {
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                default: result.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        return result
    }

    // MARK: Certificates

    /// What a certificate and key say, checked: the key belongs to the certificate and it hasn't expired.
    public struct TLSCheck: Sendable, Equatable {
        public let problem: String?
        public let subject: String?
        public let names: [String]
        public let validUntil: Date?
        public let issuer: String?
        public let fingerprint: String?
        public let validFrom: Date?
        public let keyMatches: Bool
        public var isGood: Bool { problem == nil && keyMatches }
    }

    public static func checkTLS(certificate: String, key: String? = nil, now: Date = .now) -> TLSCheck {
        guard let der = pemBlocks(certificate, label: "CERTIFICATE").first,
              let certificateRef = SecCertificateCreateWithData(nil, der as CFData) else {
            return TLSCheck(problem: String(localized: "The certificate file has no PEM certificate."), subject: nil, names: [], validUntil: nil,
                            issuer: nil, fingerprint: nil, validFrom: nil, keyMatches: false)
        }
        let subject = SecCertificateCopySubjectSummary(certificateRef) as String?
        let fields = [kSecOIDSubjectAltName, kSecOIDX509V1ValidityNotAfter, kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1IssuerName]
        let values = SecCertificateCopyValues(certificateRef, fields as CFArray, nil) as? [String: Any]
        let issuer = ((values?[kSecOIDX509V1IssuerName as String] as? [String: Any])?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? [])
            .compactMap { $0[kSecPropertyKeyValue as String] as? String }.joined(separator: ", ")
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        let validFrom = ((values?[kSecOIDX509V1ValidityNotBefore as String] as? [String: Any])?[kSecPropertyKeyValue as String] as? NSNumber)
            .map { Date(timeIntervalSinceReferenceDate: $0.doubleValue) }
        let names = ((values?[kSecOIDSubjectAltName as String] as? [String: Any])?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? [])
            .compactMap { $0[kSecPropertyKeyValue as String] as? String }
        let validUntil = ((values?[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any])?[kSecPropertyKeyValue as String] as? NSNumber)
            .map { Date(timeIntervalSinceReferenceDate: $0.doubleValue) }
        func found(_ problem: String?, matches: Bool = false) -> TLSCheck {
            TLSCheck(problem: problem, subject: subject, names: names, validUntil: validUntil,
                     issuer: issuer.isEmpty ? nil : issuer, fingerprint: fingerprint, validFrom: validFrom, keyMatches: matches)
        }
        if let validFrom, now < validFrom { return found(String(localized: "The certificate is not yet valid.")) }
        if let validUntil, validUntil <= now {
            return found(String(localized: "The certificate expired on \(validUntil.formatted(date: .abbreviated, time: .omitted))."))
        }
        guard let key else { return found(nil) }
        guard let mine = publicKey(ofPrivateKey: key) else { return found(String(localized: "The key file has no private key this Mac can read.")) }
        guard let certificateKey = SecCertificateCopyKey(certificateRef),
              let theirs = SecKeyCopyExternalRepresentation(certificateKey, nil) as Data?, mine == theirs else {
            return found(String(localized: "The private key doesn't belong to the certificate."))
        }
        return found(nil, matches: true)
    }

    /// The DER bytes of each PEM block with `label`.
    static func pemBlocks(_ text: String, label: String) -> [Data] {
        let pattern = "-----BEGIN \(label)-----([A-Za-z0-9+/=\\s]+?)-----END \(label)-----"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Data(base64Encoded: text[$0].filter { !$0.isWhitespace }) }
        }
    }

    /// The public key of a PEM private key, as Security writes a certificate's: PKCS #1 for RSA, X9.63 for EC.
    /// Reads PKCS #8, PKCS #1 (RSA) and SEC 1 (EC) keys, without any keychain.
    static func publicKey(ofPrivateKey pem: String) -> Data? {
        if let der = pemBlocks(pem, label: "RSA PRIVATE KEY").first { return rsaPublicKey(pkcs1: der) }
        if let der = pemBlocks(pem, label: "EC PRIVATE KEY").first ?? pemBlocks(pem, label: "PRIVATE KEY").first {
            if let key = try? P256.Signing.PrivateKey(derRepresentation: der) { return key.publicKey.x963Representation }
            if let key = try? P384.Signing.PrivateKey(derRepresentation: der) { return key.publicKey.x963Representation }
            if let key = try? P521.Signing.PrivateKey(derRepresentation: der) { return key.publicKey.x963Representation }
            // OpenSSL writes a private value that starts with a zero byte one byte short, which CryptoKit refuses.
            if let scalar = ecPrivateScalar(der) ?? pkcs8Key(der).flatMap(ecPrivateScalar) { return ecPublicKey(scalar: scalar) }
            if let inner = pkcs8Key(der) { return rsaPublicKey(pkcs1: inner) }
        }
        return nil
    }

    private static func rsaPublicKey(pkcs1 der: Data) -> Data? {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let key = SecKeyCreateWithData(der as CFData, attributes, nil), let publicKey = SecKeyCopyPublicKey(key) else { return nil }
        return SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
    }

    /// The private value of a SEC 1 ECPrivateKey: SEQUENCE { INTEGER 1, OCTET STRING value, … }.
    static func ecPrivateScalar(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        guard bytes.count > 7, bytes[0] == 0x30 else { return nil }
        var at = bytes[1] & 0x80 == 0 ? 2 : 2 + Int(bytes[1] & 0x7f)
        guard at + 5 <= bytes.count, bytes[at] == 0x02, bytes[at + 1] == 1, bytes[at + 2] == 1 else { return nil }
        at += 3
        guard bytes[at] == 0x04, bytes[at + 1] & 0x80 == 0 else { return nil }
        let length = Int(bytes[at + 1])
        at += 2
        guard length > 0, at + length <= bytes.count else { return nil }
        return Data(bytes[at..<(at + length)])
    }

    /// The X9.63 public key of an EC private value, its curve told by its length, padded to the curve's.
    static func ecPublicKey(scalar: Data) -> Data? {
        func padded(_ size: Int) -> Data { Data(repeating: 0, count: max(0, size - scalar.count)) + scalar }
        switch scalar.count {
        case ...32: return (try? P256.Signing.PrivateKey(rawRepresentation: padded(32)))?.publicKey.x963Representation
        case ...48: return (try? P384.Signing.PrivateKey(rawRepresentation: padded(48)))?.publicKey.x963Representation
        case ...66: return (try? P521.Signing.PrivateKey(rawRepresentation: padded(66)))?.publicKey.x963Representation
        default: return nil
        }
    }

    /// The key inside a PKCS #8 PrivateKeyInfo: SEQUENCE { version, algorithm, OCTET STRING key, … }.
    static func pkcs8Key(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        var at = 0
        func header() -> (tag: UInt8, length: Int)? {
            guard at + 2 <= bytes.count else { return nil }
            let tag = bytes[at]
            var length = Int(bytes[at + 1])
            at += 2
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count <= 4, at + count <= bytes.count else { return nil }
                length = bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) }
                at += count
            }
            return (tag, length)
        }
        guard header()?.tag == 0x30 else { return nil }
        guard let version = header(), version.tag == 0x02 else { return nil }
        at += version.length
        guard let algorithm = header(), algorithm.tag == 0x30 else { return nil }
        at += algorithm.length
        guard let key = header(), key.tag == 0x04, at + key.length <= bytes.count else { return nil }
        return Data(bytes[at..<(at + key.length)])
    }
}
