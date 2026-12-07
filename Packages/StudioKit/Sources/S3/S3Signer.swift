import CryptoKit
import Foundation

/// AWS Signature Version 4 for S3, as AWS's "Authenticating Requests (AWS Signature Version 4)" lays it out: the
/// canonical request, the string to sign and the derived key — in headers, or in a presigned URL's query.
public struct S3Signer: Sendable {
    public var accessKey: String
    public var secretKey: String
    public var sessionToken: String?
    public var region: String
    public var service = "s3"

    public init(accessKey: String, secretKey: String, sessionToken: String? = nil, region: String) {
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.sessionToken = sessionToken
        self.region = region
    }

    /// The hash of an empty body, and the marker for a body that isn't hashed (allowed for S3 in headers).
    public static let emptyHash = hex(SHA256.hash(data: Data()))
    public static let unsignedPayload = "UNSIGNED-PAYLOAD"

    /// The headers to send — `x-amz-date`, `x-amz-content-sha256`, the token and `Authorization` — for a request
    /// whose path is already encoded and whose query is given raw. `headers` are the other headers to sign.
    public func sign(method: String, host: String, path: String, query: [String: String], headers: [String: String] = [:],
                     payloadHash: String, date: Date = Date()) -> [String: String] {
        let (stamp, day) = Self.stamps(date)
        var signed = headers.reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value.trimmingCharacters(in: .whitespaces) }
        signed["host"] = host
        signed["x-amz-date"] = stamp
        signed["x-amz-content-sha256"] = payloadHash
        if let sessionToken { signed["x-amz-security-token"] = sessionToken }
        let names = signed.keys.sorted()
        let canonical = [
            method, path, Self.canonicalQuery(query),
            names.map { "\($0):\(signed[$0]!)\n" }.joined(),
            names.joined(separator: ";"), payloadHash,
        ].joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let signature = self.signature(canonical, stamp: stamp, day: day, scope: scope)
        var out = signed
        out["host"] = nil
        out["Authorization"] = "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(names.joined(separator: ";")), Signature=\(signature)"
        return out
    }

    /// The query that makes a URL work without headers for `expires` seconds (at most a week).
    public func presignedQuery(method: String, host: String, path: String, query: [String: String] = [:],
                               expires: Int, date: Date = Date()) -> [String: String] {
        let (stamp, day) = Self.stamps(date)
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        var all = query
        all["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256"
        all["X-Amz-Credential"] = "\(accessKey)/\(scope)"
        all["X-Amz-Date"] = stamp
        all["X-Amz-Expires"] = String(min(max(expires, 1), 604_800))
        all["X-Amz-SignedHeaders"] = "host"
        if let sessionToken { all["X-Amz-Security-Token"] = sessionToken }
        let canonical = [method, path, Self.canonicalQuery(all), "host:\(host)\n", "host", Self.unsignedPayload].joined(separator: "\n")
        all["X-Amz-Signature"] = signature(canonical, stamp: stamp, day: day, scope: scope)
        return all
    }

    private func signature(_ canonical: String, stamp: String, day: String, scope: String) -> String {
        let toSign = ["AWS4-HMAC-SHA256", stamp, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data("AWS4\(secretKey)".utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)))
        }
        return Self.hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: key))
    }

    /// Keys and values encoded as SigV4 wants, sorted by key.
    public static func canonicalQuery(_ query: [String: String]) -> String {
        let pairs: [(key: String, value: String)] = query.map { (encode($0.key), encode($0.value)) }
        let sorted = pairs.sorted { (a, b) -> Bool in a.key == b.key ? a.value < b.value : a.key < b.key }
        return sorted.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let unreservedAndSlash = unreserved.union(CharacterSet(charactersIn: "/"))

    /// Everything but letters, digits and `-._~` percent-encoded, as UTF-8; `/` kept in a path.
    public static func encode(_ text: String, keepingSlash: Bool = false) -> String {
        text.addingPercentEncoding(withAllowedCharacters: keepingSlash ? unreservedAndSlash : unreserved) ?? text
    }

    static func stamps(_ date: Date) -> (stamp: String, day: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let day = String(format: "%04d%02d%02d", c.year!, c.month!, c.day!)
        return (day + String(format: "T%02d%02d%02dZ", c.hour!, c.minute!, c.second!), day)
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
