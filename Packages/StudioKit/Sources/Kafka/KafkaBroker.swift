import Foundation
import Network
import Secrets
import Security

/// One TCP (or TLS) connection to one broker: requests go one at a time, each waiting for its answer; SASL
/// signs in first when the cluster asks for it.
actor KafkaBroker {
    let host: String
    let port: Int
    private let settings: KafkaConnection
    private var connection: NWConnection?
    private var correlation: Int32 = 0
    private var tail: Task<Void, Never>?
    private let queue = DispatchQueue(label: "ai-studio.kafka.broker")

    init(host: String, port: Int, settings: KafkaConnection) {
        self.host = host
        self.port = port
        self.settings = settings
    }

    deinit { connection?.cancel() }

    var address: String { "\(host):\(port)" }

    func close() {
        connection?.cancel()
        connection = nil
    }

    /// A request's answer, past its header; requests made at once go in turn.
    func request(_ api: Int16, version: Int16, _ body: Data, timeout: Duration = .seconds(30)) async throws -> KafkaReader {
        let previous = tail
        let task = Task<KafkaReader, any Error> {
            await previous?.value
            return try await self.exchange(api, version: version, body, timeout: timeout)
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    private func exchange(_ api: Int16, version: Int16, _ body: Data, timeout: Duration) async throws -> KafkaReader {
        if connection == nil { try await open() }
        guard let connection else { throw KafkaFailure(message: "No connection to \(address).") }
        do {
            return try await Self.within(timeout, address: address) { [self] in
                try await self.send(api, version: version, body, on: connection)
            }
        } catch {
            close()
            throw error
        }
    }

    private func send(_ api: Int16, version: Int16, _ body: Data, on connection: NWConnection) async throws -> KafkaReader {
        correlation &+= 1
        let id = correlation
        var header = KafkaWriter()
        header.int16(api)
        header.int16(version)
        header.int32(id)
        header.nullableString("ai-studio")
        var frame = KafkaWriter()
        frame.int32(Int32(header.data.count + body.count))
        frame.raw(header.data)
        frame.raw(body)
        try await Self.write(frame.data, on: connection)
        var sizeReader = KafkaReader(try await Self.read(4, on: connection))
        let size = Int(try sizeReader.int32())
        guard size >= 4, size < 512 * 1024 * 1024 else { throw KafkaFailure(message: "\(address) sent a frame of \(size) bytes.") }
        var reader = KafkaReader(try await Self.read(size, on: connection))
        let answered = try reader.int32()
        guard answered == id else { throw KafkaFailure(message: "\(address) answered request \(answered), not \(id).") }
        return reader
    }

    private func open() async throws {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw KafkaFailure(message: "A bad port in \(address).") }
        let parameters: NWParameters = settings.security.usesTLS ? NWParameters(tls: try Self.tlsOptions(settings.tls, host: host, queue: queue), tcp: NWProtocolTCP.Options()) : .tcp
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        try await Self.within(.seconds(15), address: address) { [queue] in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resumed = KafkaOnce()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.claim() { continuation.resume() }
                    case .failed(let error), .waiting(let error):
                        if resumed.claim() { continuation.resume(throwing: error) }
                    case .cancelled:
                        if resumed.claim() { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        }
        connection.stateUpdateHandler = nil
        self.connection = connection
        if settings.security.usesSASL {
            do {
                try await authenticate(on: connection)
            } catch {
                close()
                throw error
            }
        }
    }

    /// TLS with the cluster's own authorities and the client's certificate, when set.
    static func tlsOptions(_ tls: KafkaConnection.TLS, host: String, queue: DispatchQueue) throws -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        guard !tls.isDefault else { return options }
        func read(_ path: String, _ what: String) throws -> Data {
            guard let data = FileManager.default.contents(atPath: path) else { throw KafkaFailure(message: "The \(what) \(path) can't be read.") }
            return data
        }
        let client: ClientIdentity?
        do {
            if let keystore = tls.keystore {
                client = try ClientIdentity.pkcs12(read(keystore, "keystore"), password: tls.keystorePassword ?? "")
            } else if let certificate = tls.certificate {
                client = try ClientIdentity.pem(certificate: read(certificate, "client certificate"), key: tls.key.map { try read($0, "client key") },
                                                password: tls.keyPassword)
            } else {
                client = nil
            }
        } catch let failure as ClientIdentity.Failure {
            throw KafkaFailure(message: "Client certificate: \(failure.message)")
        }
        if let client, let identity = sec_identity_create_with_certificates(client.identity, client.chain as CFArray) {
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
        }
        var authorities: [Data] = []
        if let path = tls.authorities {
            authorities = ClientIdentity.certificates(pem: try read(path, "certificate authority file")).map { SecCertificateCopyData($0) as Data }
            guard !authorities.isEmpty else { throw KafkaFailure(message: "\(path) holds no PEM certificate.") }
        }
        if !authorities.isEmpty || !tls.checksHostName {
            let name = tls.checksHostName ? host : nil
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trustRef, complete in
                let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                if !authorities.isEmpty {
                    SecTrustSetAnchorCertificates(trust, authorities.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) } as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                }
                SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, name as CFString?))
                complete(SecTrustEvaluateWithError(trust, nil))
            }, queue)
        }
        return options
    }

    private func authenticate(on connection: NWConnection) async throws {
        var handshake = KafkaWriter()
        handshake.string(settings.mechanism.rawValue)
        var answer = try await send(17, version: 1, handshake.data, on: connection)
        let code = try answer.int16()
        let offered = try answer.array { try $0.string() }
        guard code == 0 else {
            throw KafkaFailure(message: "\(address) doesn't take \(settings.mechanism.rawValue); it offers \(offered.joined(separator: ", ")).")
        }
        switch settings.mechanism {
        case .plain:
            _ = try await saslStep(Data("\u{0}\(settings.user)\u{0}\(settings.password)".utf8), on: connection)
        case .scramSHA256, .scramSHA512:
            var scram = KafkaSCRAM(hash: settings.mechanism == .scramSHA256 ? .sha256 : .sha512, user: settings.user, password: settings.password)
            let challenge = try await saslStep(Data(scram.first.utf8), on: connection)
            let final = try scram.final(for: String(decoding: challenge, as: UTF8.self))
            let confirmation = try await saslStep(Data(final.utf8), on: connection)
            guard scram.verify(String(decoding: confirmation, as: UTF8.self)) else {
                throw KafkaFailure(message: "\(address) didn't prove it knows the password.")
            }
        case .oauthBearer:
            // RFC 7628: the GS2 header, the token and the extensions, each ended by ^A, and one more ^A.
            let token = try await Self.bearerToken(settings)
            let extensions = settings.oauth.extensions.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\u{1}" }.joined()
            _ = try await saslStep(Data("n,,\u{1}auth=Bearer \(token)\u{1}\(extensions)\u{1}".utf8), on: connection)
        }
    }

    /// The token to sign in with: from the OAuth server, an unsecured one for a development cluster, or the password.
    static func bearerToken(_ settings: KafkaConnection) async throws -> String {
        let oauth = settings.oauth
        if let endpoint = oauth.tokenEndpoint {
            return try await KafkaTokens.shared.token(endpoint: endpoint, clientID: oauth.clientID ?? settings.user,
                                                      clientSecret: oauth.clientSecret ?? settings.password, scope: oauth.scope)
        }
        if let principal = oauth.principal { return unsecuredToken(principal: principal, scope: oauth.scope) }
        guard !settings.password.isEmpty else {
            throw KafkaFailure(message: "OAUTHBEARER needs a token: the OAuth server's address with a client id and secret, or the token as the password.")
        }
        return settings.password
    }

    /// A JWT with `"alg":"none"`, as librdkafka and the Java client make for clusters that check none.
    static func unsecuredToken(principal: String, scope: String?, now: Date = .now) -> String {
        func encode(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data()
            return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var claims: [String: Any] = ["sub": principal, "iat": Int(now.timeIntervalSince1970), "exp": Int(now.timeIntervalSince1970) + 3600]
        if let scope { claims["scope"] = scope }
        return encode(["alg": "none"]) + "." + encode(claims) + "."
    }

    private func saslStep(_ bytes: Data, on connection: NWConnection) async throws -> Data {
        var body = KafkaWriter()
        body.bytes(bytes)
        var answer = try await send(36, version: 1, body.data, on: connection)
        let code = try answer.int16()
        let message = try answer.nullableString()
        let reply = try answer.bytes() ?? Data()
        guard code == 0 else {
            throw KafkaFailure(message: message.map { "Kafka didn't sign in: \($0)" } ?? "Kafka didn't sign in (\(KafkaFailure.name(code))).")
        }
        return reply
    }

    // MARK: - Network

    private static func write(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func read(_ count: Int, on connection: NWConnection) async throws -> Data {
        var collected = Data()
        while collected.count < count {
            let wanted = count - collected.count
            let piece: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: wanted) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: KafkaFailure(message: "The broker closed the connection."))
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            collected.append(piece)
        }
        return collected
    }

    private static func within<T: Sendable>(_ limit: Duration, address: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw KafkaFailure(message: "\(address) didn't answer in \(limit.components.seconds) s.")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}

/// Resumes a continuation once, whichever callback comes first.
final class KafkaOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

public struct KafkaFailure: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }

    init(message: String) { self.message = message }

    init(code: Int16, about subject: String) {
        message = "\(subject): \(Self.name(code))"
    }

    static func name(_ code: Int16) -> String {
        switch code {
        case 1: "offset out of range"
        case 3: "no such topic or partition"
        case 5: "no leader for the partition"
        case 6: "not the partition's leader"
        case 7: "request timed out"
        case 14: "the coordinator is still loading"
        case 15: "no coordinator available"
        case 16: "not the coordinator"
        case 29: "not allowed to read the topic"
        case 30: "not allowed to read the group"
        case 31: "not allowed on the cluster"
        case 33: "the SASL mechanism isn't enabled"
        case 35: "the broker doesn't support this request's version"
        case 58: "wrong user or password"
        case 69: "no such group"
        case 87: "the record was refused"
        default: "error \(code)"
        }
    }
}

/// OAUTHBEARER tokens from OAuth servers' client-credentials grant, kept until a minute before they expire so
/// that every broker connection doesn't ask again.
actor KafkaTokens {
    static let shared = KafkaTokens()
    private var tokens: [String: (token: String, expires: Date)] = [:]

    func token(endpoint: URL, clientID: String, clientSecret: String, scope: String?) async throws -> String {
        let key = [endpoint.absoluteString, clientID, clientSecret, scope ?? ""].joined(separator: "\n")
        if let kept = tokens[key], kept.expires > .now.addingTimeInterval(60) { return kept.token }
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let basic = Data("\(Self.formEncoded(clientID)):\(Self.formEncoded(clientSecret))".utf8).base64EncodedString()
        request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        var form = "grant_type=client_credentials"
        if let scope { form += "&scope=" + Self.formEncoded(scope) }
        request.httpBody = Data(form.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let token = answer?["access_token"] as? String else {
            let reason = (answer?["error_description"] ?? answer?["error"]).map { "\($0)" } ?? "HTTP \(status)"
            throw KafkaFailure(message: "The OAuth server \(endpoint.host() ?? endpoint.absoluteString) gave no token: \(reason).")
        }
        let lifetime = (answer?["expires_in"] as? NSNumber)?.doubleValue ?? 300
        tokens[key] = (token, .now.addingTimeInterval(lifetime))
        return token
    }

    /// RFC 6749 §2.3.1: the client id and secret are form-encoded before they go into Basic.
    static func formEncoded(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
