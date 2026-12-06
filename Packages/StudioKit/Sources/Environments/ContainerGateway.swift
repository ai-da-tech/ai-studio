import Foundation
import Network

/// Which hosts a container may reach through the gateway: everything but the blocked ones, or only the allowed ones
/// (and the usual package registries). Patterns as sbx writes them: `api.example.com`, or `*.corp.example.com` for
/// the hosts under it. A blocked host is never reached, whatever else allows it.
public struct GatewayPolicy: Sendable, Equatable {
    public var allowed: [String]
    public var denied: [String]
    public var onlyAllowed: Bool

    public init(allowed: [String] = [], denied: [String] = [], onlyAllowed: Bool = false) {
        self.allowed = allowed
        self.denied = denied
        self.onlyAllowed = onlyAllowed
    }

    /// What an agent needs to install itself and the project's packages when only allowed hosts get through.
    public static let essentials = [
        "github.com", "*.github.com", "*.githubusercontent.com", "registry.npmjs.org", "nodejs.org", "pypi.org", "files.pythonhosted.org",
        "deb.debian.org", "security.debian.org", "proxy.golang.org", "sum.golang.org", "crates.io", "static.crates.io", "index.crates.io",
        "repo.maven.apache.org", "pub.dev", "storage.googleapis.com",
    ]

    public func allows(_ host: String) -> Bool {
        if denied.contains(where: { Self.matches($0, host) }) { return false }
        guard onlyAllowed else { return true }
        return (allowed + Self.essentials).contains { Self.matches($0, host) }
    }

    static func matches(_ pattern: String, _ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let pattern = pattern.lowercased().trimmingCharacters(in: .whitespaces)
        if pattern == "*" { return true }
        if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst())) }
        return host == pattern
    }
}

/// AI Studio's gateway for Apple containers, a proxy on this Mac that their requests go through. On a container
/// network limited to this Mac it is the only way out, so the policy holds whatever runs inside: `CONNECT` tunnels
/// and plain HTTP to hosts the policy allows, the rest answered 403 and counted. It also keeps CLI agents' API keys
/// on the Mac: an agent inside is given `http://<gateway>/anthropic` (or `/openai`) as its API and a placeholder as
/// its key, and the gateway sends its requests on to the API over TLS with the real key in the placeholder's place.
public final class ContainerGateway: @unchecked Sendable {
    public static let shared = ContainerGateway()

    /// Where a path prefix goes: an API's host, over TLS unless a test says otherwise.
    public struct Route: Sendable, Equatable {
        public let host: String
        public let port: UInt16
        public let tls: Bool

        public init(host: String, port: UInt16 = 443, tls: Bool = true) {
            self.host = host
            self.port = port
            self.tls = tls
        }
    }

    public static let defaultRoutes: [String: Route] = [
        "anthropic": Route(host: "api.anthropic.com"),
        "openai": Route(host: "api.openai.com"),
    ]

    /// Requests to one host since the gateway started, let through or not.
    public struct Request: Identifiable, Sendable, Equatable {
        public var id: String { "\(isAllowed ? "allowed" : "blocked") \(host)" }
        public let host: String
        public let isAllowed: Bool
        public var count: Int
        public var lastSeen: Date
    }

    /// An IPv4 network whose machines may use the gateway; anything else is turned away, so that the Mac's own
    /// network can't borrow the keys.
    public struct Subnet: Sendable, Equatable {
        let base: UInt32
        let mask: UInt32

        /// `192.168.64.0/24`.
        public init?(_ text: String) {
            let parts = text.split(separator: "/")
            guard parts.count == 2, let bits = Int(parts[1]), (0...32).contains(bits), let base = Self.address(String(parts[0])) else { return nil }
            mask = bits == 0 ? 0 : UInt32.max << (32 - UInt32(bits))
            self.base = base & mask
        }

        public func contains(_ address: String) -> Bool {
            guard let value = Self.address(address) else { return false }
            return value & mask == base
        }

        static func address(_ text: String) -> UInt32? {
            let octets = text.split(separator: ".").compactMap { UInt8($0) }
            guard octets.count == 4 else { return nil }
            return octets.reduce(0) { $0 << 8 | UInt32($1) }
        }
    }

    private let queue = DispatchQueue(label: "tech.ai-da.studio.gateway")
    private let routes: [String: Route]
    private let allowsLoopback: Bool
    private var listener: NWListener?
    private var policy = GatewayPolicy()
    private var keys: [String: String] = [:]
    private var subnets: [Subnet] = []
    private var log: [String: Request] = [:]
    private var boundPort: UInt16?

    /// `allowsLoopback` lets this Mac itself in, for tests.
    public init(routes: [String: Route] = ContainerGateway.defaultRoutes, allowsLoopback: Bool = false) {
        self.routes = routes
        self.allowsLoopback = allowsLoopback
    }

    // MARK: Settings

    public var port: UInt16? { queue.sync { boundPort } }

    public func update(policy: GatewayPolicy) { queue.sync { self.policy = policy } }

    /// Containers on these networks may use it.
    public func allow(_ subnets: [Subnet]) { queue.sync { self.subnets = subnets } }

    /// The key requests carrying `placeholder` are sent on with.
    public func setKey(_ key: String, placeholder: String) { queue.sync { keys[placeholder] = key } }

    public var requests: [Request] { queue.sync { log.values.sorted { $0.lastSeen > $1.lastSeen } } }

    // MARK: Listening

    /// Listens on `port` on every IPv4 address of this Mac (0: one the system picks), turning away all but the
    /// containers' networks; returns the port. Started once.
    @discardableResult
    public func start(port: UInt16 = 0) async throws -> UInt16 {
        if let boundPort = self.port { return boundPort }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Resumed()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.once() { continuation.resume(returning: listener.port?.rawValue ?? port) }
                case .failed(let error):
                    if resumed.once() { continuation.resume(throwing: error) }
                case .cancelled:
                    if resumed.once() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        queue.sync {
            self.listener = listener
            boundPort = bound
        }
        return bound
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            boundPort = nil
        }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard isAllowedPeer(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        readHead(connection, buffer: Data())
    }

    private func isAllowedPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        let address: String
        switch host {
        case .ipv4(let ipv4): address = "\(ipv4)"
        case .ipv6(let ipv6):
            // An IPv4 peer on a dual-stack socket: ::ffff:a.b.c.d.
            let text = "\(ipv6)"
            guard text.hasPrefix("::ffff:") else { return allowsLoopback && text == "::1" }
            address = String(text.dropFirst("::ffff:".count))
        default: return false
        }
        let bare = address.split(separator: "%").first.map(String.init) ?? address
        if allowsLoopback, bare.hasPrefix("127.") { return true }
        return subnets.contains { $0.contains(bare) }
    }

    private func readHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) {
                let head = HTTPHead(Data(buffer[..<end.lowerBound]))
                let rest = Data(buffer[end.upperBound...])
                if let head { self.handle(head, rest: rest, from: connection) } else { self.refuse(connection, status: "400 Bad Request") }
            } else if isComplete || error != nil || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self.readHead(connection, buffer: buffer)
            }
        }
    }

    private func handle(_ head: HTTPHead, rest: Data, from client: NWConnection) {
        if head.method == "CONNECT" {
            guard let (host, port) = Self.hostAndPort(head.target, defaultPort: 443) else { return refuse(client, status: "400 Bad Request") }
            guard record(host, allowed: policy.allows(host)) else { return refuse(client, status: "403 Forbidden") }
            open(host: host, port: port, tls: false, for: client) { upstream in
                client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                if !rest.isEmpty { upstream.send(content: rest, completion: .contentProcessed { _ in }) }
            }
        } else if let url = URL(string: head.target), let scheme = url.scheme?.lowercased(), scheme == "http", let host = url.host() {
            guard record(host, allowed: policy.allows(host)) else { return refuse(client, status: "403 Forbidden") }
            var path = url.path(percentEncoded: true)
            if path.isEmpty { path = "/" }
            if let query = url.query(percentEncoded: true) { path += "?" + query }
            let forwarded = head.forwarded(target: path, host: url.port.map { "\(host):\($0)" } ?? host, keys: [:])
            open(host: host, port: UInt16(url.port ?? 80), tls: false, for: client) { upstream in
                upstream.send(content: forwarded + rest, completion: .contentProcessed { _ in })
            }
        } else if let (route, path) = route(for: head.target) {
            record(route.host, allowed: true)
            let forwarded = head.forwarded(target: path, host: route.host, keys: keys)
            open(host: route.host, port: route.port, tls: route.tls, for: client) { upstream in
                upstream.send(content: forwarded + rest, completion: .contentProcessed { _ in })
            }
        } else {
            refuse(client, status: "404 Not Found")
        }
    }

    /// `/anthropic/v1/messages` → Anthropic's API and `/v1/messages`.
    private func route(for target: String) -> (Route, String)? {
        guard target.hasPrefix("/") else { return nil }
        let parts = target.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let route = routes[String(first)] else { return nil }
        return (route, "/" + (parts.count > 1 ? String(parts[1]) : ""))
    }

    @discardableResult
    private func record(_ host: String, allowed: Bool) -> Bool {
        let key = "\(allowed ? "allowed" : "blocked") \(host.lowercased())"
        var entry = log[key] ?? Request(host: host.lowercased(), isAllowed: allowed, count: 0, lastSeen: .now)
        entry.count += 1
        entry.lastSeen = .now
        log[key] = entry
        return allowed
    }

    private func refuse(_ client: NWConnection, status: String) {
        let body = "AI Studio's gateway: \(status)\n"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        client.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in client.cancel() })
    }

    private func open(host: String, port: UInt16, tls: Bool, for client: NWConnection, ready: @escaping @Sendable (NWConnection) -> Void) {
        let parameters = tls ? NWParameters(tls: NWProtocolTLS.Options()) : NWParameters.tcp
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .https, using: parameters)
        let started = Resumed()
        upstream.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard started.once() else { return }
                ready(upstream)
                self?.pipe(client, upstream)
            case .failed, .waiting:
                guard started.once() else { return upstream.cancel() }
                upstream.cancel()
                self?.refuse(client, status: "502 Bad Gateway")
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    /// Bytes both ways until both sides are done.
    private func pipe(_ a: NWConnection, _ b: NWConnection) {
        let open = Counter(2)
        let finish: @Sendable () -> Void = {
            if open.decrement() == 0 {
                a.cancel()
                b.cancel()
            }
        }
        pump(from: a, to: b, done: finish)
        pump(from: b, to: a, done: finish)
    }

    private func pump(from source: NWConnection, to target: NWConnection, done: @escaping @Sendable () -> Void) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { return done() }
            if let data, !data.isEmpty {
                target.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil { return done() }
                    if isComplete || error != nil {
                        target.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in done() })
                    } else {
                        self.pump(from: source, to: target, done: done)
                    }
                })
            } else if isComplete || error != nil {
                target.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in done() })
            } else {
                self.pump(from: source, to: target, done: done)
            }
        }
    }

    static func hostAndPort(_ target: String, defaultPort: UInt16) -> (String, UInt16)? {
        if target.hasPrefix("[") {
            guard let close = target.firstIndex(of: "]") else { return nil }
            let host = String(target[target.index(after: target.startIndex)..<close])
            let after = target[target.index(after: close)...]
            return (host, after.hasPrefix(":") ? UInt16(after.dropFirst()) ?? defaultPort : defaultPort)
        }
        let parts = target.split(separator: ":")
        guard let host = parts.first, !host.isEmpty else { return nil }
        guard parts.count == 2 else { return parts.count == 1 ? (String(host), defaultPort) : nil }
        guard let port = UInt16(parts[1]) else { return nil }
        return (String(host), port)
    }
}

/// A request's line and headers.
struct HTTPHead: Equatable {
    let method: String
    let target: String
    let version: String
    let headers: [(name: String, value: String)]

    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let words = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard words.count == 3 else { return nil }
        method = String(words[0]).uppercased()
        target = String(words[1])
        version = String(words[2])
        headers = lines.dropFirst().compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]).trimmingCharacters(in: .whitespaces), String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
    }

    static func == (a: HTTPHead, b: HTTPHead) -> Bool {
        a.method == b.method && a.target == b.target && a.version == b.version && a.headers.map(\.name) == b.headers.map(\.name) && a.headers.map(\.value) == b.headers.map(\.value)
    }

    /// The request as sent on: to `target` on `host`, one request per connection, without the proxy's own
    /// headers, a placeholder in any header replaced by its key.
    func forwarded(target: String, host: String, keys: [String: String]) -> Data {
        let dropped: Set<String> = ["host", "connection", "proxy-connection", "proxy-authorization", "keep-alive"]
        var lines = ["\(method) \(target) \(version)", "Host: \(host)"]
        for header in headers where !dropped.contains(header.name.lowercased()) {
            var value = header.value
            for (placeholder, key) in keys where value.contains(placeholder) {
                value = value.replacingOccurrences(of: placeholder, with: key)
            }
            lines.append("\(header.name): \(value)")
        }
        lines.append("Connection: close")
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

/// A flag set once, for continuations resumed from callbacks that may come more than once.
private final class Resumed: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func once() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) { self.value = value }

    func decrement() -> Int {
        lock.withLock {
            value -= 1
            return value
        }
    }
}
