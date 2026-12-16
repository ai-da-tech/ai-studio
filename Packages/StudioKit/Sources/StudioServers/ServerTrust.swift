import CryptoKit
import Foundation
import Security
import Synchronization

/// A self-hosted server's own certificate authority, trusted for that server alone: Elasticsearch under ECK, a
/// company's GitLab or tracker sign their certificates with a CA of their own that this Mac doesn't know, and every
/// call failed with "A TLS error caused the secure connection to fail" (the user, 2026-12-16, Elastic APM). The CA
/// is named by its SHA-256 (`<PREFIX>_CA_SHA256`) or given as a PEM file (`<PREFIX>_CA_FILE`); the server's name is
/// still checked against its certificate, and the Mac's own authorities still count. Or the certificate isn't
/// checked at all (`<PREFIX>_SKIP_VERIFY`), the user's call for a server of their own (2026-12-16).
public struct ServerTrust: Sendable {
    /// SHA-256 of the trusted certificates, upper-case hex.
    let fingerprints: Set<String>
    /// The trusted certificates read from files, as DER.
    let certificates: [Data]
    /// Any certificate is taken, whoever signed it and whatever it names.
    let skipsVerify: Bool

    public init(fingerprints: [String] = [], certificates: [Data] = [], skipsVerify: Bool = false) {
        self.fingerprints = Set(fingerprints.map(Self.normalized).filter { !$0.isEmpty })
        self.certificates = certificates
        self.skipsVerify = skipsVerify
    }

    /// From `<prefix>_CA_SHA256` (one or more, separated by commas), `<prefix>_CA_FILE` and `<prefix>_SKIP_VERIFY`.
    public static func from(environment: [String: String], prefix: String) -> ServerTrust {
        let fingerprints = (environment["\(prefix)_CA_SHA256"] ?? "").split(separator: ",").map(String.init)
        var certificates: [Data] = []
        if let path = environment["\(prefix)_CA_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
           let text = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) {
            certificates = Self.certificates(inPEM: text)
        }
        let skips = ["true", "1", "yes"].contains((environment["\(prefix)_SKIP_VERIFY"] ?? "").trimmingCharacters(in: .whitespaces).lowercased())
        return ServerTrust(fingerprints: fingerprints, certificates: certificates, skipsVerify: skips)
    }

    public var isEmpty: Bool { fingerprints.isEmpty && certificates.isEmpty && !skipsVerify }

    static func normalized(_ fingerprint: String) -> String {
        fingerprint.uppercased().filter { $0.isHexDigit }
    }

    static func fingerprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
    }

    static func certificates(inPEM text: String) -> [Data] {
        text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
            guard let body = block.components(separatedBy: "-----END CERTIFICATE-----").first else { return nil }
            return Data(base64Encoded: body.filter { !$0.isWhitespace })
        }
    }

    /// The certificates to trust as anchors for a server that sent `chain`: those of the files, and those of the chain
    /// named by their SHA-256.
    func anchors(in chain: [Data]) -> [Data] {
        certificates + chain.filter { fingerprints.contains(Self.fingerprint($0)) }
    }

    /// A session that trusts the CA as well as the Mac's own, and remembers what each server sent for `explain`.
    public func session(timeout: TimeInterval = 60) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        return URLSession(configuration: configuration, delegate: TrustDelegate(trust: self), delegateQueue: nil)
    }

    /// The request, tried again on a fresh connection when the certificate wasn't trusted: an address balanced over
    /// several ingress replicas, one without the server's certificate, answered every sixth connection with
    /// "Kubernetes Ingress Controller Fake Certificate" (lime's Elasticsearch, 2026-12-16).
    public static func data(for request: URLRequest, in session: URLSession, tries: Int = 3) async throws -> (Data, URLResponse) {
        var attempt = 1
        while true {
            do {
                return try await session.data(for: request)
            } catch let error as NSError where attempt < tries && error.domain == NSURLErrorDomain && certificateErrors.contains(error.code) {
                attempt += 1
            }
        }
    }

    static let certificateErrors = [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                                    NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid]

    // MARK: What went wrong

    struct Seen: Sendable {
        /// Who signed the last certificate the server sent: its CA, or the CA above.
        let authority: String
        /// The SHA-256 of that last certificate.
        let fingerprint: String
    }

    private static let seen = Mutex<[String: Seen]>([:])

    static func remember(_ chain: [SecCertificate], for host: String) {
        guard let last = chain.last else { return }
        let der = SecCertificateCopyData(last) as Data
        let name = SecCertificateCopySubjectSummary(last).map { $0 as String } ?? "an unnamed authority"
        seen.withLock { $0[host.lowercased()] = Seen(authority: name, fingerprint: fingerprint(der)) }
    }

    static func seenChain(of host: String) -> Seen? {
        seen.withLock { $0[host.lowercased()] }
    }

    /// What to tell the agent and the user when the server's certificate wasn't trusted: whose it is and how to trust
    /// it; nil when the error isn't about the certificate.
    public func explain(_ error: any Error, host: String, prefix: String) -> String? {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain, Self.certificateErrors.contains(error.code) else { return nil }
        guard let seen = Self.seenChain(of: host) else {
            return "\(host)'s secure connection failed (\(error.localizedDescription)). If it uses its own certificate authority, give that authority's SHA-256 in \(prefix)_CA_SHA256, or its certificate in \(prefix)_CA_FILE; or turn on \(prefix)_SKIP_VERIFY not to check the certificate."
        }
        if isEmpty {
            return "\(host)'s certificate is signed by “\(seen.authority)”, which this Mac doesn't trust (\(error.localizedDescription)). If that is your organization's own authority, trust it for this server: set \(prefix)_CA_SHA256 to \(seen.fingerprint) in the server's settings, or give its certificate file in \(prefix)_CA_FILE; or turn on \(prefix)_SKIP_VERIFY not to check the certificate."
        }
        return "\(host)'s certificate isn't signed by the authority given in \(prefix)_CA_SHA256 or \(prefix)_CA_FILE, or doesn't name \(host) (\(error.localizedDescription)). The server sent “\(seen.authority)”, SHA-256 \(seen.fingerprint)."
    }
}

/// Trusts what `ServerTrust` names, on top of the Mac's own authorities; the name is checked as always.
final class TrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let trust: ServerTrust

    init(trust: ServerTrust) {
        self.trust = trust
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        let chain = (SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate]) ?? []
        ServerTrust.remember(chain, for: challenge.protectionSpace.host)
        if trust.skipsVerify { return (.useCredential, URLCredential(trust: serverTrust)) }
        let anchors = trust.anchors(in: chain.map { SecCertificateCopyData($0) as Data }).compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !anchors.isEmpty else { return (.performDefaultHandling, nil) }
        SecTrustSetAnchorCertificates(serverTrust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(serverTrust, false)
        if SecTrustEvaluateWithError(serverTrust, nil) { return (.useCredential, URLCredential(trust: serverTrust)) }
        // Apple's rules for TLS certificates refuse a server certificate valid for more than 825 days, whoever signed
        // it — ECK gives Elasticsearch one for twenty years ("not standards compliant"). For the authority the user
        // named, the chain is checked as X.509 — signed by it, within its dates — and the name by hand.
        let host = challenge.protectionSpace.host
        SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
        guard let leaf = chain.first, SecTrustEvaluateWithError(serverTrust, nil), Self.names(leaf).contains(where: { Self.matches($0, host) }) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: serverTrust))
    }

    /// The DNS names a certificate is for.
    static func names(_ certificate: SecCertificate) -> [String] {
        guard let values = SecCertificateCopyValues(certificate, [kSecOIDSubjectAltName] as CFArray, nil) as? [CFString: Any],
              let alternative = values[kSecOIDSubjectAltName] as? [CFString: Any],
              let entries = alternative[kSecPropertyKeyValue] as? [[CFString: Any]] else { return [] }
        return entries.compactMap { entry in
            guard (entry[kSecPropertyKeyLabel] as? String) == "DNS Name" else { return nil }
            return entry[kSecPropertyKeyValue] as? String
        }
    }

    /// A certificate's name and a host: the same, case aside, or `*.example.com` for one label under it.
    static func matches(_ name: String, _ host: String) -> Bool {
        let name = name.lowercased(), host = host.lowercased()
        if name == host { return true }
        guard name.hasPrefix("*.") else { return false }
        let suffix = name.dropFirst(1)
        return host.hasSuffix(suffix) && !host.dropLast(suffix.count).contains(".") && host.count > suffix.count
    }
}
