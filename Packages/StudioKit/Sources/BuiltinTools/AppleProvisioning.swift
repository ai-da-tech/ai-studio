import Foundation
import Security

extension ArtifactInspection {
    static func provisioning(_ data: Data) throws -> Self {
        var decoder: CMSDecoder?
        guard !data.isEmpty, CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
              data.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, $0.count) }) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess else { throw CocoaError(.fileReadCorruptFile) }
        var content: CFData?
        guard CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var signer: SecCertificate?
        _ = CMSDecoderCopySignerCert(decoder, 0, &signer)
        return try profileContents(content as Data, signer: signer.flatMap { SecCertificateCopySubjectSummary($0) as String? })
    }

    static func profileContents(_ data: Data, signer: String?) throws -> Self {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let uuid = plist["UUID"] as? String, let expiry = plist["ExpirationDate"] as? Date,
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var rows = ["UUID = " + uuid, "ExpirationDate = " + expiry.ISO8601Format()]
        if let signer { rows.append("CMS.signer = " + signer) }
        for key in ["Name", "TeamName", "TeamIdentifier", "Platform", "ProvisionsAllDevices"] {
            if let value = plist[key] as? String { rows.append(key + " = " + value) }
            if let values = plist[key] as? [String] { rows.append(key + " = " + values.joined(separator: ", ")) }
            if let value = plist[key] as? Bool { rows.append(key + " = " + String(value)) }
        }
        if let devices = plist["ProvisionedDevices"] as? [String] {
            rows.append("ProvisionedDevices.count = \(devices.count)")
        }
        let certificates = plist["DeveloperCertificates"] as? [Data] ?? []
        let subjects = certificates.prefix(64).map { bytes -> String in
            guard let cert = SecCertificateCreateWithData(nil, bytes as CFData),
                  let subject = SecCertificateCopySubjectSummary(cert) else { return "?" }
            return subject as String
        }
        let keys = entitlements.keys.sorted()
        let permissions = try keys.prefix(512).map { key in
            let json = try JSONSerialization.data(withJSONObject: entitlements[key]!, options: [.fragmentsAllowed, .sortedKeys])
            return key + " = " + String(decoding: json, as: UTF8.self)
        }
        return Self(format: "Apple provisioning", groups: [
            Group(key: "Profile", rows: rows), Group(key: "DeveloperCertificates", rows: subjects),
            Group(key: "Entitlements", rows: permissions)
        ], incomplete: keys.count > 512 || certificates.count > 64)
    }
}
