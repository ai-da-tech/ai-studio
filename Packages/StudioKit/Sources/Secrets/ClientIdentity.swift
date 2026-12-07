import CommonCrypto
import CryptoKit
import Foundation
import Security

/// A client certificate with its private key, made from the files servers hand out — PEM (`client.crt` with
/// `client.key`) or PKCS#12 (`.p12`, `.pfx`) — and kept in this process's memory only: nothing goes into the
/// keychain. PEM is wrapped into PKCS#12 here, as macOS makes an identity from that alone without a keychain.
public struct ClientIdentity: @unchecked Sendable {
    public let identity: SecIdentity
    /// The certificates that came after the client's own, sent along so the server can build the chain.
    public let chain: [SecCertificate]

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// From PKCS#12 data and its password.
    public static func pkcs12(_ data: Data, password: String) throws -> ClientIdentity {
        let options: [String: Any] = [kSecImportExportPassphrase as String: password, kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        switch status {
        case errSecSuccess: break
        case errSecAuthFailed, errSecPkcs12VerifyFailure: throw Failure(message: "The certificate's password is wrong.")
        default: throw Failure(message: "The certificate can't be read: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)").")
        }
        guard let first = (items as? [[String: Any]])?.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let found = first[kSecImportItemIdentity as String] else { throw Failure(message: "The file holds no certificate with its private key.") }
        let identity = found as! SecIdentity // a CF type: `as?` can't check it
        var leaf: SecCertificate?
        SecIdentityCopyCertificate(identity, &leaf)
        let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate] ?? []).filter { certificate in
            leaf.map { SecCertificateCopyData($0) as Data != SecCertificateCopyData(certificate) as Data } ?? true
        }
        return ClientIdentity(identity: identity, chain: chain)
    }

    /// From a PEM certificate (with whatever chain follows it) and a PEM private key: PKCS#8, PKCS#1 RSA or SEC1 EC,
    /// encrypted PKCS#8 with `password`. The key may also sit in the certificate's file.
    public static func pem(certificate: Data, key: Data?, password: String? = nil) throws -> ClientIdentity {
        let certificates = PEM.blocks(in: certificate).filter { $0.label == "CERTIFICATE" }.map(\.der)
        guard !certificates.isEmpty else { throw Failure(message: "The certificate file holds no PEM certificate.") }
        let keyBlocks = PEM.blocks(in: key ?? certificate).filter { $0.label.hasSuffix("PRIVATE KEY") }
        guard let block = keyBlocks.first else { throw Failure(message: "No PEM private key was found.") }
        if block.headers["Proc-Type"]?.contains("ENCRYPTED") == true {
            throw Failure(message: "The key is encrypted the old OpenSSL way; convert it with `openssl pkcs8 -topk8`.")
        }
        let info: Data
        switch block.label {
        case "PRIVATE KEY": info = block.der
        case "RSA PRIVATE KEY": info = PKCS8.wrapRSA(block.der)
        case "EC PRIVATE KEY": info = try PKCS8.wrapEC(block.der)
        case "ENCRYPTED PRIVATE KEY":
            guard let password, !password.isEmpty else { throw Failure(message: "The key is encrypted: give its password.") }
            info = try PKCS8.decrypt(block.der, password: password)
        default: throw Failure(message: "A \(block.label.lowercased()) can't be used.")
        }
        let passphrase = UUID().uuidString
        return try pkcs12(try PKCS12.make(key: info, certificates: certificates, password: passphrase), password: passphrase)
    }

    /// The certificates of a PEM file, such as a certificate authority's bundle.
    public static func certificates(pem: Data) -> [SecCertificate] {
        PEM.blocks(in: pem).filter { $0.label == "CERTIFICATE" || $0.label == "TRUSTED CERTIFICATE" }
            .compactMap { SecCertificateCreateWithData(nil, $0.der as CFData) }
    }
}

/// PEM blocks: `-----BEGIN <label>-----`, optional `Name: value` headers, base64, `-----END <label>-----`.
enum PEM {
    struct Block {
        let label: String
        let headers: [String: String]
        let der: Data
    }

    static func blocks(in data: Data) -> [Block] {
        let text = String(decoding: data, as: UTF8.self)
        var blocks: [Block] = []
        var label: String?
        var headers: [String: String] = [:]
        var body = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                label = String(line.dropFirst(11).dropLast(5))
                headers = [:]
                body = ""
            } else if line.hasPrefix("-----END "), let current = label {
                if let der = Data(base64Encoded: body) { blocks.append(Block(label: current, headers: headers, der: der)) }
                label = nil
            } else if label != nil {
                if let colon = line.firstIndex(of: ":"), body.isEmpty {
                    headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                } else {
                    body += line
                }
            }
        }
        return blocks
    }
}

/// Just enough DER to read a key's structure and write PKCS#12.
enum DER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let count = content.count
        if count < 0x80 {
            out.append(UInt8(count))
        } else {
            var length = withUnsafeBytes(of: UInt64(count).bigEndian, Array.init).drop { $0 == 0 }
            if length.isEmpty { length = [0] }
            out.append(0x80 | UInt8(length.count))
            out.append(contentsOf: length)
        }
        return out + content
    }

    static func sequence(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }
    static func set(_ parts: Data...) -> Data { tlv(0x31, parts.reduce(Data(), +)) }
    static func octets(_ data: Data) -> Data { tlv(0x04, data) }
    static func explicit(_ number: UInt8, _ content: Data) -> Data { tlv(0xA0 | number, content) }
    static let null = Data([0x05, 0x00])

    static func integer(_ value: Int) -> Data {
        var bytes = withUnsafeBytes(of: UInt64(value).bigEndian, Array.init).drop { $0 == 0 }
        if bytes.isEmpty || bytes.first! & 0x80 != 0 { bytes.insert(0, at: bytes.startIndex) }
        return tlv(0x02, Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let numbers = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out = Data([UInt8(numbers[0] * 40 + numbers[1])])
        for number in numbers.dropFirst(2) {
            var chunk = [UInt8(number & 0x7F)]
            var rest = number >> 7
            while rest > 0 { chunk.insert(UInt8(rest & 0x7F) | 0x80, at: 0); rest >>= 7 }
            out.append(contentsOf: chunk)
        }
        return tlv(0x06, out)
    }

    /// The elements directly inside a constructed value: (tag, whole element, content).
    static func children(of data: Data) throws -> [(tag: UInt8, element: Data, content: Data)] {
        var items: [(UInt8, Data, Data)] = []
        var index = data.startIndex
        while index < data.endIndex {
            let start = index
            let tag = data[index]
            index += 1
            guard index < data.endIndex else { throw ClientIdentity.Failure(message: "The key's DER is cut short.") }
            var length = Int(data[index])
            index += 1
            if length & 0x80 != 0 {
                let bytes = length & 0x7F
                guard bytes <= 4, index + bytes <= data.endIndex else { throw ClientIdentity.Failure(message: "The key's DER is malformed.") }
                length = data[index..<index + bytes].reduce(0) { $0 << 8 | Int($1) }
                index += bytes
            }
            guard index + length <= data.endIndex else { throw ClientIdentity.Failure(message: "The key's DER is cut short.") }
            items.append((tag, Data(data[start..<index + length]), Data(data[index..<index + length])))
            index += length
        }
        return items
    }
}

enum PKCS8 {
    /// PKCS#1 `RSAPrivateKey` inside a `PrivateKeyInfo`.
    static func wrapRSA(_ pkcs1: Data) -> Data {
        DER.sequence(DER.integer(0), DER.sequence(DER.oid("1.2.840.113549.1.1.1"), DER.null), DER.octets(pkcs1))
    }

    /// SEC1 `ECPrivateKey` inside a `PrivateKeyInfo`, its curve taken from the key's own parameters.
    static func wrapEC(_ sec1: Data) throws -> Data {
        guard let outer = try DER.children(of: sec1).first, outer.tag == 0x30,
              let parameters = try DER.children(of: outer.content).first(where: { $0.tag == 0xA0 }),
              let curve = try DER.children(of: parameters.content).first, curve.tag == 0x06
        else { throw ClientIdentity.Failure(message: "The EC key doesn't name its curve; save it as PKCS#8 (`openssl pkcs8 -topk8 -nocrypt`).") }
        return DER.sequence(DER.integer(0), DER.sequence(DER.oid("1.2.840.10045.2.1"), curve.element), DER.octets(sec1))
    }
    /// An `EncryptedPrivateKeyInfo` opened: PBES2 with PBKDF2 (HMAC-SHA1, -SHA256 or -SHA512) and AES-CBC or
    /// 3DES-CBC, as `openssl pkcs8 -topk8` writes it.
    static func decrypt(_ encrypted: Data, password: String) throws -> Data {
        func fail() -> ClientIdentity.Failure { ClientIdentity.Failure(message: "The encrypted key is in a form AI Studio can't open (only PBES2 with PBKDF2).") }
        guard let outer = try DER.children(of: encrypted).first, outer.tag == 0x30 else { throw fail() }
        let top = try DER.children(of: outer.content)
        guard top.count == 2, top[1].tag == 0x04 else { throw fail() }
        let algorithm = try DER.children(of: top[0].content)
        guard algorithm.count == 2, algorithm[0].element == DER.oid("1.2.840.113549.1.5.13") else { throw fail() }
        let parameters = try DER.children(of: algorithm[1].content)
        guard parameters.count == 2 else { throw fail() }
        let kdf = try DER.children(of: parameters[0].content)
        guard kdf.count == 2, kdf[0].element == DER.oid("1.2.840.113549.1.5.12") else { throw fail() }
        let pbkdf2 = try DER.children(of: kdf[1].content)
        guard pbkdf2.count >= 2, pbkdf2[0].tag == 0x04, pbkdf2[1].tag == 0x02 else { throw fail() }
        let salt = pbkdf2[0].content
        let iterations = pbkdf2[1].content.reduce(0) { $0 << 8 | Int($1) }
        var prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
        if let named = pbkdf2.dropFirst(2).first(where: { $0.tag == 0x30 }), let oid = try DER.children(of: named.content).first?.element {
            switch oid {
            case DER.oid("1.2.840.113549.2.7"): prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
            case DER.oid("1.2.840.113549.2.9"): prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            case DER.oid("1.2.840.113549.2.11"): prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
            default: throw fail()
            }
        }
        let scheme = try DER.children(of: parameters[1].content)
        guard scheme.count == 2, scheme[1].tag == 0x04 else { throw fail() }
        let cipher: (CCAlgorithm, Int)
        switch scheme[0].element {
        case DER.oid("2.16.840.1.101.3.4.1.2"): cipher = (CCAlgorithm(kCCAlgorithmAES), 16)
        case DER.oid("2.16.840.1.101.3.4.1.22"): cipher = (CCAlgorithm(kCCAlgorithmAES), 24)
        case DER.oid("2.16.840.1.101.3.4.1.42"): cipher = (CCAlgorithm(kCCAlgorithmAES), 32)
        case DER.oid("1.2.840.113549.3.7"): cipher = (CCAlgorithm(kCCAlgorithm3DES), 24)
        default: throw fail()
        }
        var key = Data(count: cipher.1)
        let passwordBytes = Array(password.utf8)
        let status = key.withUnsafeMutableBytes { keyBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, passwordBytes.count, saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     prf, UInt32(iterations), keyBytes.bindMemory(to: UInt8.self).baseAddress, cipher.1)
            }
        }
        guard status == kCCSuccess else { throw fail() }
        let info = try PKCS12.crypt(CCOperation(kCCDecrypt), algorithm: cipher.0, data: top[1].content, key: key, iv: scheme[1].content)
        // A wrong password mostly fails on the padding; when it doesn't, what comes out isn't a PrivateKeyInfo.
        guard let first = try? DER.children(of: info).first, first.tag == 0x30, first.element.count == info.count else {
            throw ClientIdentity.Failure(message: "The key can't be opened: the password is wrong.")
        }
        return info
    }
}

/// A PKCS#12 file written in memory: the key, shrouded with pbeWithSHAAnd3-KeyTripleDES-CBC as macOS expects
/// (it skips a key left in the clear), and the certificates in one SafeContents, sealed by the HMAC-SHA1 check.
enum PKCS12 {
    static func make(key info: Data, certificates: [Data], password: String) throws -> Data {
        let keyID = DER.sequence(DER.oid("1.2.840.113549.1.9.21"), DER.set(DER.octets(Data(Insecure.SHA1.hash(data: certificates[0])))))
        let iterations = 2048
        let keySalt = random(8)
        let encrypted = try crypt(CCOperation(kCCEncrypt), algorithm: CCAlgorithm(kCCAlgorithm3DES), data: info,
                                  key: derive(password: password, salt: keySalt, id: 1, iterations: iterations, length: 24),
                                  iv: derive(password: password, salt: keySalt, id: 2, iterations: iterations, length: 8))
        let shrouded = DER.sequence(DER.sequence(DER.oid("1.2.840.113549.1.12.1.3"), DER.sequence(DER.octets(keySalt), DER.integer(iterations))),
                                    DER.octets(encrypted))
        let keyBag = DER.sequence(DER.oid("1.2.840.113549.1.12.10.1.2"), DER.explicit(0, shrouded), DER.set(keyID))
        let certificateBags = certificates.enumerated().map { index, der in
            let bag = DER.sequence(DER.oid("1.2.840.113549.1.9.22.1"), DER.explicit(0, DER.octets(der)))
            return index == 0
                ? DER.sequence(DER.oid("1.2.840.113549.1.12.10.1.3"), DER.explicit(0, bag), DER.set(keyID))
                : DER.sequence(DER.oid("1.2.840.113549.1.12.10.1.3"), DER.explicit(0, bag))
        }
        let data = "1.2.840.113549.1.7.1"
        func contentInfo(_ bags: [Data]) -> Data { DER.sequence(DER.oid(data), DER.explicit(0, DER.octets(DER.tlv(0x30, bags.reduce(Data(), +))))) }
        let authenticatedSafe = DER.sequence(contentInfo([keyBag]), contentInfo(certificateBags))
        let salt = random(8)
        let macKey = derive(password: password, salt: salt, id: 3, iterations: iterations, length: 20)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey)))
        let macData = DER.sequence(DER.sequence(DER.sequence(DER.oid("1.3.14.3.2.26"), DER.null), DER.octets(mac)), DER.octets(salt), DER.integer(iterations))
        return DER.sequence(DER.integer(3), DER.sequence(DER.oid(data), DER.explicit(0, DER.octets(authenticatedSafe))), macData)
    }

    static func random(_ count: Int) -> Data {
        var bytes = Data(count: count)
        _ = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return bytes
    }

    /// CBC with PKCS#7 padding.
    static func crypt(_ operation: CCOperation, algorithm: CCAlgorithm, data: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: data.count + 32)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { outBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(operation, algorithm, CCOptions(kCCOptionPKCS7Padding), keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                dataBytes.baseAddress, data.count, outBytes.baseAddress, outCount, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw ClientIdentity.Failure(message: "The key can't be opened: the password is wrong or the cipher unknown.") }
        return out.prefix(moved)
    }

    /// RFC 7292 appendix B with SHA-1: the password as BMPString with its terminating zero.
    static func derive(password: String, salt: Data, id: UInt8, iterations: Int, length: Int) -> Data {
        let v = 64
        var passwordBytes = Data()
        for unit in password.utf16 { passwordBytes.append(UInt8(unit >> 8)); passwordBytes.append(UInt8(unit & 0xFF)) }
        passwordBytes.append(contentsOf: [0, 0])
        func fill(_ data: Data) -> Data {
            guard !data.isEmpty else { return Data() }
            let count = v * ((data.count + v - 1) / v)
            return Data((0..<count).map { data[data.startIndex + $0 % data.count] })
        }
        var i = fill(salt) + fill(passwordBytes)
        let d = Data(repeating: id, count: v)
        var out = Data()
        while out.count < length {
            var a = Data(Insecure.SHA1.hash(data: d + i))
            for _ in 1..<iterations { a = Data(Insecure.SHA1.hash(data: a)) }
            out.append(a)
            let b = fill(a)
            // Each v-byte block of I becomes (I_j + B + 1) mod 2^(v·8).
            var blocks = Data()
            for start in stride(from: 0, to: i.count, by: v) {
                var block = Array(i[i.startIndex + start..<i.startIndex + start + v])
                var carry = 1
                for index in stride(from: v - 1, through: 0, by: -1) {
                    let sum = Int(block[index]) + Int(b[b.startIndex + index]) + carry
                    block[index] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
                blocks.append(contentsOf: block)
            }
            i = blocks
        }
        return out.prefix(length)
    }
}
