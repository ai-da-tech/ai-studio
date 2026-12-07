import Foundation
import Secrets
import Security
import Synchronization

/// A database's TCP connection: bytes written and read exactly, and TLS started at once or in the middle, as
/// PostgreSQL and MySQL ask for it after their first words. URLSession's stream task carries it, with the
/// system's TLS and certificate checks.
public actor DBSocket {
    public struct Closed: LocalizedError {
        public let errorDescription: String?
    }

    public let host: String
    public let port: Int
    private let session: URLSession
    private let task: URLSessionStreamTask
    private var buffer = Data()
    private var start = 0
    private var closed = false
    private let timeout: TimeInterval
    /// Why TLS turned the server down, when it did: told instead of the stream's own error.
    private var tlsDelegate: TLSDelegate?

    /// `verifiesCertificate` false takes any certificate the server shows, as libpq's `sslmode=require` does: the
    /// connection is encrypted, the server not checked.
    public init(host: String, port: Int, timeout: TimeInterval = 30, verifiesCertificate: Bool = true) {
        self.host = host
        self.port = port
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        session = URLSession(configuration: configuration, delegate: verifiesCertificate ? nil : TrustingDelegate(), delegateQueue: nil)
        task = session.streamTask(withHostName: host, port: port)
        task.resume()
    }

    /// The server's certificate checked against `authorities` (the system's roots when empty) or not at all, and the
    /// client's certificate shown when the server asks for one.
    public init(host: String, port: Int, timeout: TimeInterval = 30, trust: Trust) {
        self.host = host
        self.port = port
        self.timeout = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        let delegate = TLSDelegate(trust, host: host)
        tlsDelegate = delegate
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        task = session.streamTask(withHostName: host, port: port)
        task.resume()
    }

    /// What TLS trusts and shows, read from a connection's files.
    public struct Trust: @unchecked Sendable {
        public var authorities: [SecCertificate] = []
        public var identity: ClientIdentity?
        public var verifies = true

        public init(authorities: [SecCertificate] = [], identity: ClientIdentity? = nil, verifies: Bool = true) {
            self.authorities = authorities
            self.identity = identity
            self.verifies = verifies
        }

        public init(_ files: SQLConnection.TLSFiles) throws {
            func read(_ path: String, _ what: String) throws -> Data {
                let expanded = (path as NSString).expandingTildeInPath
                guard let data = FileManager.default.contents(atPath: expanded) else { throw Closed(errorDescription: "The \(what) \(path) can't be read.") }
                return data
            }
            verifies = files.verifies
            if let path = files.authorities {
                let expanded = (path as NSString).expandingTildeInPath
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: expanded, isDirectory: &isFolder), isFolder.boolValue {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: expanded)) ?? []
                    authorities = names.sorted().flatMap { name in
                        FileManager.default.contents(atPath: (expanded as NSString).appendingPathComponent(name)).map(ClientIdentity.certificates(pem:)) ?? []
                    }
                } else {
                    authorities = ClientIdentity.certificates(pem: try read(path, "certificate authority file"))
                }
                guard !authorities.isEmpty else { throw Closed(errorDescription: "\(path) holds no PEM certificate.") }
            }
            if let path = files.certificate {
                let certificate = try read(path, "client certificate")
                let lower = path.lowercased()
                identity = lower.hasSuffix(".p12") || lower.hasSuffix(".pfx")
                    ? try ClientIdentity.pkcs12(certificate, password: "")
                    : try ClientIdentity.pem(certificate: certificate, key: try files.key.map { try read($0, "client key") })
            }
        }
    }

    deinit {
        task.cancel()
        session.invalidateAndCancel()
    }

    /// TLS from here on, the server's certificate checked as Safari would.
    public func startTLS() {
        task.startSecureConnection()
    }

    public func write(_ data: Data) async throws {
        guard !closed else { throw Closed(errorDescription: "The connection to \(host) is closed.") }
        do {
            try await task.write(data, timeout: timeout)
        } catch {
            throw tlsFailure ?? Self.explain(error, host: host, port: port)
        }
    }

    private var tlsFailure: Closed? {
        tlsDelegate?.failure.withLock { $0 }.map { Closed(errorDescription: "TLS with \(host) failed: \($0)") }
    }

    /// Exactly `count` bytes.
    public func read(_ count: Int) async throws -> Data {
        while available < count { try await fill() }
        defer { consume(count) }
        return buffer.subdata(in: start..<start + count)
    }

    public func readByte() async throws -> UInt8 {
        try await read(1)[0]
    }

    /// Up to the next CR LF, without it.
    public func readLine() async throws -> Data {
        while true {
            if let index = buffer[start...].firstIndex(of: 0x0A), index > start, buffer[index - 1] == 0x0D {
                let line = buffer.subdata(in: start..<index - 1)
                consume(index + 1 - start)
                return line
            }
            try await fill()
        }
    }

    public func close() {
        closed = true
        task.cancel()
        session.invalidateAndCancel()
    }

    private var available: Int { buffer.count - start }

    private func consume(_ count: Int) {
        start += count
        if start > 1 << 20 || start == buffer.count {
            buffer.removeSubrange(0..<start)
            start = 0
        }
    }

    private func fill() async throws {
        guard !closed else { throw Closed(errorDescription: "The connection to \(host) is closed.") }
        let data: Data?
        let atEnd: Bool
        do {
            (data, atEnd) = try await task.readData(ofMinLength: 1, maxLength: 256 * 1024, timeout: timeout * 20)
        } catch {
            throw tlsFailure ?? Self.explain(error, host: host, port: port)
        }
        if let data, !data.isEmpty {
            buffer.append(data)
        } else if atEnd {
            closed = true
            if let tlsFailure { throw tlsFailure }
            if let tlsDelegate, tlsDelegate.trust.identity == nil {
                throw Closed(errorDescription: "\(host) closed the connection — a server that wants a client certificate does so when none is shown.")
            }
            throw Closed(errorDescription: "\(host) closed the connection.")
        }
    }

    static func explain(_ error: any Error, host: String, port: Int) -> any Error {
        let code = (error as? URLError)?.code
        switch code {
        case .cannotConnectToHost?, .cannotFindHost?, .timedOut?, .networkConnectionLost?, .notConnectedToInternet?:
            return Closed(errorDescription: "\(host):\(port) can't be reached: \(error.localizedDescription)")
        case .serverCertificateUntrusted?, .serverCertificateHasBadDate?, .serverCertificateHasUnknownRoot?, .serverCertificateNotYetValid?, .secureConnectionFailed?:
            return Closed(errorDescription: "TLS with \(host) failed: \(error.localizedDescription)")
        default:
            if (error as NSError).domain == NSPOSIXErrorDomain {
                return Closed(errorDescription: "\(host):\(port) can't be reached: \(String(cString: strerror(Int32((error as NSError).code))))")
            }
            return error
        }
    }
}

/// Takes the server's certificate as it is, for a connection asked to be encrypted without checking whom it reaches.
private final class TrustingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.answer(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.answer(challenge)
    }

    static func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

/// TLS on the connection's own terms: its authorities as the only roots, or no check, and its client certificate.
final class TLSDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let trust: DBSocket.Trust
    let host: String
    let failure = Mutex<String?>(nil)

    init(_ trust: DBSocket.Trust, host: String) {
        self.trust = trust
        self.host = host
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let serverTrust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            if !trust.verifies { return (.useCredential, URLCredential(trust: serverTrust)) }
            SecTrustSetPolicies(serverTrust, SecPolicyCreateSSL(true, host as CFString))
            if !trust.authorities.isEmpty {
                SecTrustSetAnchorCertificates(serverTrust, trust.authorities as CFArray)
                SecTrustSetAnchorCertificatesOnly(serverTrust, true)
            }
            var error: CFError?
            guard SecTrustEvaluateWithError(serverTrust, &error) else {
                var reason = error.map { CFErrorCopyDescription($0) as String } ?? "The server's certificate isn't trusted"
                if !reason.hasSuffix(".") { reason += "." }
                failure.withLock { $0 = trust.authorities.isEmpty ? "\(reason) Give the server's certificate authority, or turn the check off." : reason }
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: serverTrust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity = trust.identity else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(identity: identity.identity, certificates: identity.chain.isEmpty ? nil : identity.chain, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
