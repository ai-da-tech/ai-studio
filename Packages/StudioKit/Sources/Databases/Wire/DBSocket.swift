import Foundation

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
            throw Self.explain(error, host: host, port: port)
        }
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
            throw Self.explain(error, host: host, port: port)
        }
        if let data, !data.isEmpty {
            buffer.append(data)
        } else if atEnd {
            closed = true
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
