import Databases
import Foundation
import MCPKit
import Network
import Secrets
import Security

/// One cluster's API server. Lists, objects and logs are read with GET; what the user starts on purpose — a port
/// forward, a shell, a debug container — opens a stream or adds the container, after the page has asked. It trusts
/// the cluster's own certificate authorities from the kubeconfig and signs in with its token, token file or
/// credential plugin.
public actor KubeClient {
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        /// The API server's HTTP status, when it answered.
        public let status: Int?
        public var errorDescription: String? { message }
        public var isForbidden: Bool { status == 403 }

        public init(message: String, status: Int?) {
            self.message = message
            self.status = status
        }
    }

    public let context: KubeContext
    private let session: URLSession
    private var token: String?
    private var tokenExpires: Date?

    public init(_ context: KubeContext) throws {
        if context.looksLikeProduction {
            throw Failure(message: "“\(context.name)” looks like a production cluster; AI Studio doesn't connect to those.", status: nil)
        }
        var client: ClientIdentity?
        if case .clientCertificate(let certificate, let key) = context.credentials {
            do {
                client = try ClientIdentity.pem(certificate: certificate, key: key.isEmpty ? nil : key)
            } catch {
                throw Failure(message: "“\(context.name)”'s client certificate: \(error.localizedDescription)", status: nil)
            }
        }
        self.context = context
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": "AI Studio"]
        session = URLSession(configuration: configuration, delegate: TrustDelegate(authorities: context.authorities, insecure: context.insecure,
                                                                                    serverName: context.serverName, client: client), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// The API server's answer to `path`, as JSON.
    public func get(_ path: String, query: [String: String] = [:]) async throws -> JSONNode {
        let data = try await fetch(path, query: query)
        guard let node = JSONNode.parse(String(decoding: data, as: UTF8.self)) else {
            throw Failure(message: "The API server's answer wasn't JSON.", status: nil)
        }
        return node
    }

    /// The answer as text, for logs.
    public func text(_ path: String, query: [String: String] = [:]) async throws -> String {
        String(decoding: try await fetch(path, query: query), as: UTF8.self)
    }

    public func version() async throws -> String {
        try await get("/version")["gitVersion"]?.string ?? ""
    }

    /// A WebSocket to `path`, multiplexed as Kubernetes does.
    func stream(_ path: String, query: [URLQueryItem]) async throws -> KubeStream {
        var components = URLComponents(url: context.server, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + path
        // Strictly: `&`, `=` and `+` in a command's words would otherwise split or change them.
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        components.percentEncodedQueryItems = query.map {
            URLQueryItem(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: unreserved))
        }
        guard let url = components.url else { throw Failure(message: "Not an address: \(path)", status: nil) }
        var request = URLRequest(url: url)
        request.setValue("v4.channel.k8s.io", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        if let token = try await bearer() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return KubeStream(task: session.webSocketTask(with: request))
    }

    /// The message of the Status the API server answered a refusal with, in JSON or, when YAML was asked for, YAML.
    static func statusMessage(_ data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        if let message = JSONNode.parse(text)?["message"]?.string { return message }
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("message: ") }) else { return nil }
        var message = String(line.dropFirst("message: ".count))
        if message.hasPrefix("'"), message.hasSuffix("'"), message.count >= 2 {
            message = String(message.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        } else if message.hasPrefix("\""), let decoded = JSONNode.parse(message)?.string {
            message = decoded
        }
        return message
    }

    /// A request that changes something: a debug container, a scale, a restart, a pod deleted — each after the page asked.
    func change(_ method: String, _ path: String, query: [String: String] = [:], body: Data, type: String, accept: String = "application/json") async throws -> Data {
        var components = URLComponents(url: context.server, resolvingAgainstBaseURL: false)!
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // A "+" left as it is reads as a space on the server; PromQL's regular expressions have them.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw Failure(message: "Not an address: \(path)", status: nil) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !body.isEmpty { request.httpBody = body }
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let token = try await bearer() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = Self.statusMessage(data)
            throw Failure(message: message ?? HTTPURLResponse.localizedString(forStatusCode: status), status: status)
        }
        return data
    }

    func fetch(_ path: String, query: [String: String], accept: String = "application/json") async throws -> Data {
        var components = URLComponents(url: context.server, resolvingAgainstBaseURL: false)!
        components.path = (components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path) + path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // A "+" left as it is reads as a space on the server; PromQL's regular expressions have them.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw Failure(message: "Not an address: \(path)", status: nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let token = try await bearer() { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            // The API server explains itself in a Status object.
            let message = Self.statusMessage(data)
            if status == 401 { token = nil }
            throw Failure(message: message ?? HTTPURLResponse.localizedString(forStatusCode: status), status: status)
        }
        return data
    }

    private func bearer() async throws -> String? {
        switch context.credentials {
        case .none, .clientCertificate:
            return nil
        case .token(let token):
            return token
        case .tokenFile(let path):
            guard let data = FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath) else {
                throw Failure(message: "The token file \(path) can't be read.", status: nil)
            }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        case .exec(let command, let args, let env):
            if let token, tokenExpires.map({ $0 > .now.addingTimeInterval(30) }) ?? true { return token }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = MCPConnection.toolPath
            environment.merge(env) { $1 }
            let output = try await KubeConfig.run([command] + args, environment: environment)
            let answer = JSONNode.parse(String(decoding: output, as: UTF8.self))?["status"]
            guard let fresh = answer?["token"]?.string else {
                throw Failure(message: "\(command) gave no token.", status: nil)
            }
            token = fresh
            tokenExpires = answer?["expirationTimestamp"]?.string.flatMap { try? Date($0, strategy: .iso8601) }
            return fresh
        }
    }
}

/// Trusts the cluster's own authorities (or, where the kubeconfig says so, any certificate), and shows the
/// client's certificate when the API server asks for one.
private final class TrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let authorities: [Data]
    let insecure: Bool
    let serverName: String?
    let client: ClientIdentity?

    init(authorities: [Data], insecure: Bool, serverName: String?, client: ClientIdentity?) {
        self.authorities = authorities
        self.insecure = insecure
        self.serverName = serverName
        self.client = client
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            guard let client else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(identity: client.identity, certificates: client.chain.isEmpty ? nil : client.chain, persistence: .forSession))
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        if insecure { return (.useCredential, URLCredential(trust: trust)) }
        if authorities.isEmpty { return (.performDefaultHandling, nil) }
        let anchors = authorities.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        let host = serverName ?? challenge.protectionSpace.host
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        if SecTrustEvaluateWithError(trust, nil) { return (.useCredential, URLCredential(trust: trust)) }
        // macOS refuses server certificates valid longer than 825 days, which clusters often issue themselves; Go,
        // and so kubectl, doesn't. Then the chain is checked to the cluster's own authorities alone, as X.509, and
        // the name against the certificate's.
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        guard SecTrustEvaluateWithError(trust, nil),
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              Self.names(of: leaf).contains(where: { Self.matches($0, host) })
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    /// The DNS names and IP addresses the certificate is for.
    static func names(of certificate: SecCertificate) -> [String] {
        guard let values = SecCertificateCopyValues(certificate, [kSecOIDSubjectAltName] as CFArray, nil) as? [CFString: Any],
              let field = values[kSecOIDSubjectAltName] as? [CFString: Any],
              let entries = field[kSecPropertyKeyValue] as? [[CFString: Any]]
        else { return [] }
        return entries.compactMap { $0[kSecPropertyKeyValue] as? String }
    }

    static func matches(_ name: String, _ host: String) -> Bool {
        let name = name.lowercased()
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name == host { return true }
        // IPv6 written in full or shortened.
        if name.contains(":"), host.contains(":"), let left = IPv6Address(name), let right = IPv6Address(host) { return left.rawValue == right.rawValue }
        if name.hasPrefix("*."), let dot = host.firstIndex(of: ".") { return host[dot...] == name.dropFirst() }
        return false
    }
}

extension JSONNode {
    public var string: String? {
        switch self {
        case .string(let text): text
        case .number(let raw): raw
        case .bool(let value): value ? "true" : "false"
        default: nil
        }
    }

    public var int: Int? { string.flatMap { Int($0) } }

    public var items: [JSONNode] {
        if case .array(let items) = self { return items }
        return []
    }

    public var fields: [Field] {
        if case .object(let fields) = self { return fields }
        return []
    }

    /// The value at a path of keys.
    public func at(_ path: String...) -> JSONNode? {
        var node: JSONNode? = self
        for key in path { node = node?[key] }
        return node
    }
}
