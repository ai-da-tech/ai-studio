import CryptoKit
import Foundation
import Security

/// Authenticode checks for a PKCS#7 entry of the PE certificate table, all offline:
/// the image digest (file hashed without the checksum, the certificate directory entry and the table) against the
/// SpcIndirectDataContent digest, the signed attributes' messageDigest against that content, the signer's signature
/// over the signed attributes, and the certificate chain against this Mac's trust store with network fetches off.
/// Countersignatures, timestamps, nested signatures and revocation are not checked.
enum PEAuthenticode {
    /// Largest image hashed; bigger files report `imageDigest = notComputed`.
    static let maximumImage: UInt64 = 1 << 30

    struct Layout {
        let checksumOffset: UInt64
        let directoryEntryOffset: UInt64
        let tableOffset: UInt64
        let tableSize: UInt64
    }

    // MARK: DER

    struct Node {
        let tag: UInt8
        let start: Int, value: Int, end: Int
    }

    static func node(_ b: [UInt8], _ at: Int, _ limit: Int) -> Node? {
        guard at + 2 <= limit else { return nil }
        let tag = b[at]
        var length = Int(b[at + 1]), value = at + 2
        if length & 0x80 != 0 {
            let count = length & 0x7f
            guard count >= 1, count <= 4, value + count <= limit else { return nil }
            length = b[value..<value + count].reduce(0) { $0 << 8 | Int($1) }
            value += count
        }
        guard length >= 0, value + length <= limit else { return nil }
        return Node(tag: tag, start: at, value: value, end: value + length)
    }

    static func children(_ b: [UInt8], _ parent: Node) -> [Node] {
        var result = [Node](), at = parent.value
        while at < parent.end, let child = node(b, at, parent.end) {
            result.append(child); at = child.end
        }
        return result
    }

    static func oid(_ b: [UInt8], _ n: Node) -> String? {
        guard n.tag == 0x06, n.end > n.value else { return nil }
        let bytes = b[n.value..<n.end]
        var parts = [UInt64(bytes.first! / 40), UInt64(bytes.first! % 40)], value: UInt64 = 0
        for byte in bytes.dropFirst() {
            value = value << 7 | UInt64(byte & 0x7f)
            if byte & 0x80 == 0 { parts.append(value); value = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    static let digestNames = ["1.3.14.3.2.26": "sha1", "2.16.840.1.101.3.4.2.1": "sha256",
                              "2.16.840.1.101.3.4.2.2": "sha384", "2.16.840.1.101.3.4.2.3": "sha512"]

    enum Hasher {
        case sha1(Insecure.SHA1), sha256(SHA256), sha384(SHA384), sha512(SHA512)
        init?(_ name: String) {
            switch name {
            case "sha1": self = .sha1(.init())
            case "sha256": self = .sha256(.init())
            case "sha384": self = .sha384(.init())
            case "sha512": self = .sha512(.init())
            default: return nil
            }
        }
        mutating func update(_ data: Data) {
            switch self {
            case .sha1(var h): h.update(data: data); self = .sha1(h)
            case .sha256(var h): h.update(data: data); self = .sha256(h)
            case .sha384(var h): h.update(data: data); self = .sha384(h)
            case .sha512(var h): h.update(data: data); self = .sha512(h)
            }
        }
        func finish() -> [UInt8] {
            switch self {
            case .sha1(let h): Array(h.finalize())
            case .sha256(let h): Array(h.finalize())
            case .sha384(let h): Array(h.finalize())
            case .sha512(let h): Array(h.finalize())
            }
        }
        static func digest(_ name: String, _ data: some DataProtocol) -> [UInt8]? {
            guard var hasher = Hasher(name) else { return nil }
            hasher.update(Data(data))
            return hasher.finish()
        }
    }

    /// Authenticode image digest: the file without the checksum field, the certificate directory entry and the table.
    static func imageDigest(_ file: FileHandle, size: UInt64, layout: Layout, algorithm: String) throws -> [UInt8]? {
        guard size <= maximumImage, var hasher = Hasher(algorithm),
              layout.checksumOffset + 4 <= layout.directoryEntryOffset,
              layout.directoryEntryOffset + 8 <= layout.tableOffset,
              layout.tableOffset + layout.tableSize <= size else { return nil }
        let ranges: [Range<UInt64>] = [0..<layout.checksumOffset,
                                       layout.checksumOffset + 4..<layout.directoryEntryOffset,
                                       layout.directoryEntryOffset + 8..<layout.tableOffset,
                                       layout.tableOffset + layout.tableSize..<size]
        for range in ranges where !range.isEmpty {
            try file.seek(toOffset: range.lowerBound)
            var left = range.count
            while left > 0 {
                guard let chunk = try file.read(upToCount: min(left, 4 << 20)), !chunk.isEmpty else { return nil }
                hasher.update(chunk)
                left -= chunk.count
            }
        }
        return hasher.finish()
    }

    // MARK: Verification

    static func verify(_ blob: Data, file: FileHandle, size: UInt64, layout: Layout) throws -> [String] {
        let b = [UInt8](blob)
        let hex = { (bytes: [UInt8]) in bytes.map { String(format: "%02x", $0) }.joined() }
        guard let root = node(b, 0, b.count), root.tag == 0x30,
              case let top = children(b, root), top.count >= 2, oid(b, top[0]) == "1.2.840.113549.1.7.2",
              top[1].tag == 0xA0, let signed = children(b, top[1]).first, signed.tag == 0x30 else {
            return ["verification = unreadableSignedData"]
        }
        let parts = children(b, signed)
        guard parts.count >= 4, parts[2].tag == 0x30, let signers = parts.last, signers.tag == 0x31 else {
            return ["verification = unreadableSignedData"]
        }
        // Encapsulated SpcIndirectDataContent: Authenticode stores the SEQUENCE directly and signs its value bytes;
        // plain CMS wraps it in an OCTET STRING and signs the string's contents.
        let encap = children(b, parts[2])
        guard encap.count == 2, oid(b, encap[0]) == "1.3.6.1.4.1.311.2.1.4", encap[1].tag == 0xA0,
              let content = children(b, encap[1]).first else { return ["verification = notAuthenticodeContent"] }
        let signedContent: ArraySlice<UInt8>
        let indirect: Node?
        if content.tag == 0x30 {
            signedContent = b[content.value..<content.end]; indirect = content
        } else if content.tag == 0x04 {
            signedContent = b[content.value..<content.end]
            indirect = node(b, content.value, content.end).flatMap { $0.tag == 0x30 ? $0 : nil }
        } else { indirect = nil; signedContent = [] }
        guard let indirect, case let spc = children(b, indirect), spc.count == 2,
              case let digestInfo = children(b, spc[1]), digestInfo.count == 2, digestInfo[1].tag == 0x04,
              let algorithmNode = children(b, digestInfo[0]).first, let algorithmOID = oid(b, algorithmNode) else {
            return ["verification = unreadableIndirectData"]
        }
        var rows = [String]()
        let stored = Array(b[digestInfo[1].value..<digestInfo[1].end])
        if let algorithm = digestNames[algorithmOID] {
            if let computed = try imageDigest(file, size: size, layout: layout, algorithm: algorithm) {
                rows.append(computed == stored ? "imageDigest = \(algorithm) matches"
                                               : "imageDigest = \(algorithm) mismatch stored=\(hex(stored)) computed=\(hex(computed))")
            } else { rows.append("imageDigest = \(algorithm) notComputed") }
        } else { rows.append("imageDigest = unsupportedAlgorithm \(algorithmOID)") }

        // Certificates, then the first SignerInfo.
        let certificates: [SecCertificate] = parts.first { $0.tag == 0xA0 }.map { set in
            children(b, set).filter { $0.tag == 0x30 }
                .compactMap { SecCertificateCreateWithData(nil, Data(b[$0.start..<$0.end]) as CFData) }
        } ?? []
        let signerInfos = children(b, signers)
        if signerInfos.count > 1 { rows.append("signerInfos = \(signerInfos.count) firstChecked") }
        guard let signer = signerInfos.first, case let info = children(b, signer), info.count >= 5,
              let digestOID = children(b, info[2]).first.flatMap({ oid(b, $0) }), let digestName = digestNames[digestOID],
              let attributes = info.first(where: { $0.tag == 0xA0 }),
              let signatureIndex = info.firstIndex(where: { $0.tag == 0x04 }), signatureIndex >= 1,
              let signatureOID = children(b, info[signatureIndex - 1]).first.flatMap({ oid(b, $0) }) else {
            return rows + ["signature = unreadableSignerInfo", "chain = notEvaluated"]
        }
        // messageDigest of the signed attributes covers the content.
        var messageDigest: [UInt8]?
        for attribute in children(b, attributes) {
            let pair = children(b, attribute)
            if pair.count == 2, oid(b, pair[0]) == "1.2.840.113549.1.9.4", let value = children(b, pair[1]).first, value.tag == 0x04 {
                messageDigest = Array(b[value.value..<value.end])
            }
        }
        let contentDigest = Hasher.digest(digestName, signedContent)
        rows.append(messageDigest != nil && messageDigest == contentDigest ? "contentDigest = \(digestName) matches" : "contentDigest = \(digestName) mismatch")

        // The signature covers the DER of the attributes re-tagged as SET OF.
        var signedAttributes = Array(b[attributes.start..<attributes.end])
        signedAttributes[0] = 0x31
        let signature = Data(b[info[signatureIndex].value..<info[signatureIndex].end])
        let rsa: [String: SecKeyAlgorithm] = ["sha1": .rsaSignatureMessagePKCS1v15SHA1, "sha256": .rsaSignatureMessagePKCS1v15SHA256,
                                              "sha384": .rsaSignatureMessagePKCS1v15SHA384, "sha512": .rsaSignatureMessagePKCS1v15SHA512]
        let ecdsa: [String: SecKeyAlgorithm] = ["sha1": .ecdsaSignatureMessageX962SHA1, "sha256": .ecdsaSignatureMessageX962SHA256,
                                                "sha384": .ecdsaSignatureMessageX962SHA384, "sha512": .ecdsaSignatureMessageX962SHA512]
        let algorithm: SecKeyAlgorithm?
        if signatureOID.hasPrefix("1.2.840.113549.1.1.") { algorithm = rsa[digestName] }
        else if signatureOID.hasPrefix("1.2.840.10045.") { algorithm = ecdsa[digestName] }
        else { algorithm = nil }
        guard let algorithm else { return rows + ["signature = unsupportedAlgorithm \(signatureOID)", "chain = notEvaluated"] }
        let signerCertificate = certificates.first { certificate in
            guard let key = SecCertificateCopyKey(certificate) else { return false }
            return SecKeyVerifySignature(key, algorithm, Data(signedAttributes) as CFData, signature as CFData, nil)
        }
        guard let signerCertificate else {
            return rows + ["signature = invalid", "chain = notEvaluated"]
        }
        let name = SecCertificateCopySubjectSummary(signerCertificate).map { $0 as String } ?? "?"
        rows.append("signature = valid signer=\(name.debugDescription)")

        var trust: SecTrust?
        let others = certificates.filter { $0 != signerCertificate }
        if SecTrustCreateWithCertificates([signerCertificate] + others as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
           let trust {
            SecTrustSetNetworkFetchAllowed(trust, false)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) {
                rows.append("chain = trustedOnThisMac")
            } else {
                let reason = error.map { CFErrorGetCode($0) }.map { " code=\($0)" } ?? ""
                rows.append("chain = notTrustedOnThisMac" + reason)
            }
        } else { rows.append("chain = notEvaluated") }
        return rows
    }
}
