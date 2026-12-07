import Foundation

/// Where a RabbitMQ's management API is and how to sign in, as its MCP server's settings say.
public struct RabbitConnection: Hashable, Sendable {
    /// The management API's root, without credentials: `https://mq.example.com`, `http://localhost:15672`.
    public let url: URL
    public let user: String
    public let password: String

    public init(url: URL, user: String, password: String) {
        self.url = url
        self.user = user
        self.password = password
    }

    /// Host and port, for the sidebar.
    public var place: String {
        guard let host = url.host() else { return url.absoluteString }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    /// From the amq-mcp-server-rabbitmq server's environment and arguments: `RABBITMQ_MANAGEMENT_ENDPOINT`, or one
    /// derived from `RABBITMQ_AMQP_ENDPOINT` as the server derives it (amqps → https on 443, amqp → http on 15672,
    /// or `--management-port`). Read-only unless the server may change things (`--allow-mutative-tools`).
    public static func from(environment env: [String: String], arguments: [String]) -> (connection: RabbitConnection, readOnly: Bool)? {
        let readOnly = !arguments.contains("--allow-mutative-tools")
        if let management = env["RABBITMQ_MANAGEMENT_ENDPOINT"], let connection = parse(management, schemes: ["http": nil, "https": nil]) {
            return (connection, readOnly)
        }
        guard let amqp = env["RABBITMQ_AMQP_ENDPOINT"], var components = URLComponents(string: amqp.trimmingCharacters(in: .whitespaces)) else { return nil }
        let tls: Bool
        switch components.scheme?.lowercased() {
        case "amqps": tls = true
        case "amqp": tls = false
        default: return nil
        }
        components.scheme = tls ? "https" : "http"
        var port = tls ? 443 : 15672
        if let index = arguments.firstIndex(of: "--management-port"), arguments.indices.contains(index + 1), let given = Int(arguments[index + 1]) {
            port = given
        }
        components.port = port
        components.path = ""
        guard let derived = components.string else { return nil }
        return parse(derived, schemes: ["http": nil, "https": nil]).map { ($0, readOnly) }
    }

    private static func parse(_ text: String, schemes: [String: Int?]) -> RabbitConnection? {
        guard var components = URLComponents(string: text.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(), schemes.keys.contains(scheme), components.host?.isEmpty == false
        else { return nil }
        let user = components.user ?? "guest"
        let password = components.password ?? "guest"
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let url = components.url else { return nil }
        return RabbitConnection(url: url, user: user, password: password)
    }
}

public struct RabbitOverview: Sendable {
    public let version: String
    public let cluster: String
    public let ready: Int
    public let unacked: Int
    public let queues: Int
    public let exchanges: Int
    public let connections: Int
    public let consumers: Int
}

public struct RabbitQueue: Identifiable, Hashable, Sendable {
    public var id: String { vhost + "\u{0}" + name }
    public let name: String
    public let vhost: String
    public let type: String
    public let state: String
    public let ready: Int
    public let unacked: Int
    public let messages: Int
    public let consumers: Int
    public let publishRate: Double
    public let deliverRate: Double
    public let durable: Bool
    public let autoDelete: Bool
    public let exclusive: Bool
    public let arguments: [String: String]
    public let node: String
}

public struct RabbitExchange: Identifiable, Hashable, Sendable {
    public var id: String { vhost + "\u{0}" + name }
    /// Empty for the default exchange.
    public let name: String
    public let vhost: String
    public let type: String
    public let durable: Bool
    public let autoDelete: Bool
    public let `internal`: Bool
    public let inRate: Double
    public let outRate: Double
    public let arguments: [String: String]
}

public struct RabbitBinding: Identifiable, Hashable, Sendable {
    public var id: String { [source, destination, destinationType, routingKey, propertiesKey].joined(separator: "\u{0}") }
    public let source: String
    public let destination: String
    /// `queue` or `exchange`.
    public let destinationType: String
    public let routingKey: String
    public let propertiesKey: String
}

public struct RabbitMessage: Identifiable, Sendable {
    public let id: Int
    public let payload: Data
    public let payloadBytes: Int
    public let exchange: String
    public let routingKey: String
    public let redelivered: Bool
    /// What was left in the queue after this one was taken.
    public let remaining: Int
    /// The message's properties: content type, headers and the rest, as text.
    public let properties: [String: String]
}

public struct RabbitFailure: LocalizedError {
    public let status: Int
    public let reason: String
    public var errorDescription: String? {
        switch status {
        case 401: "RabbitMQ didn't accept the user and password (401)."
        case 403: "The user may not do this (403)\(reason.isEmpty ? "" : ": \(reason)")."
        case 404: "Not found (404)\(reason.isEmpty ? "" : ": \(reason)")."
        default: "RabbitMQ answered \(status)\(reason.isEmpty ? "" : ": \(reason)")."
        }
    }
}

/// A RabbitMQ through its management HTTP API: overview, queues, exchanges and bindings; messages peeked (taken
/// and put back), published and purged.
public actor RabbitClient {
    public let connection: RabbitConnection
    private let session: URLSession

    public init(_ connection: RabbitConnection) {
        self.connection = connection
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    /// A path segment as the API wants it: everything but unreserved characters escaped, `/` too (vhost "/" is `%2F`).
    public static func segment(_ text: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    public func overview() async throws -> RabbitOverview {
        let json = try await object(try await request("GET", "/api/overview"))
        let totals = json["queue_totals"] as? [String: Any] ?? [:]
        let objects = json["object_totals"] as? [String: Any] ?? [:]
        return RabbitOverview(
            version: json["rabbitmq_version"] as? String ?? "",
            cluster: json["cluster_name"] as? String ?? "",
            ready: Self.int(totals["messages_ready"]), unacked: Self.int(totals["messages_unacknowledged"]),
            queues: Self.int(objects["queues"]), exchanges: Self.int(objects["exchanges"]),
            connections: Self.int(objects["connections"]), consumers: Self.int(objects["consumers"])
        )
    }

    public func queues() async throws -> [RabbitQueue] {
        try await array(try await request("GET", "/api/queues")).map(Self.queue)
    }

    public func queue(vhost: String, name: String) async throws -> RabbitQueue {
        Self.queue(try await object(try await request("GET", "/api/queues/\(Self.segment(vhost))/\(Self.segment(name))")))
    }

    public func exchanges() async throws -> [RabbitExchange] {
        try await array(try await request("GET", "/api/exchanges")).map { json in
            let stats = json["message_stats"] as? [String: Any] ?? [:]
            return RabbitExchange(
                name: json["name"] as? String ?? "", vhost: json["vhost"] as? String ?? "/", type: json["type"] as? String ?? "",
                durable: json["durable"] as? Bool ?? false, autoDelete: json["auto_delete"] as? Bool ?? false,
                internal: json["internal"] as? Bool ?? false,
                inRate: Self.rate(stats["publish_in_details"]), outRate: Self.rate(stats["publish_out_details"]),
                arguments: Self.texts(json["arguments"])
            )
        }
    }

    /// What a queue is bound to.
    public func bindings(ofQueue name: String, vhost: String) async throws -> [RabbitBinding] {
        try await array(try await request("GET", "/api/queues/\(Self.segment(vhost))/\(Self.segment(name))/bindings")).map(Self.binding)
    }

    /// Where an exchange sends to.
    public func bindings(fromExchange name: String, vhost: String) async throws -> [RabbitBinding] {
        try await array(try await request("GET", "/api/exchanges/\(Self.segment(vhost))/\(Self.exchangeSegment(name))/bindings/source")).map(Self.binding)
    }

    /// Up to `count` messages from the head of the queue, put back right away: they stay in the queue, marked
    /// redelivered. Payloads past `truncate` bytes are cut.
    public func peek(queue name: String, vhost: String, count: Int, truncate: Int = 50_000) async throws -> [RabbitMessage] {
        let body: [String: Any] = ["count": count, "ackmode": "ack_requeue_true", "encoding": "auto", "truncate": truncate]
        let found = try await array(try await request("POST", "/api/queues/\(Self.segment(vhost))/\(Self.segment(name))/get", json: body))
        return found.enumerated().map { index, json in
            let encoding = json["payload_encoding"] as? String ?? "string"
            let text = json["payload"] as? String ?? ""
            let payload = encoding == "base64" ? Data(base64Encoded: text) ?? Data() : Data(text.utf8)
            var properties = Self.texts(json["properties"])
            properties["headers"] = nil
            for (key, value) in Self.texts((json["properties"] as? [String: Any])?["headers"]) { properties["header: \(key)"] = value }
            return RabbitMessage(
                id: index, payload: payload, payloadBytes: Self.int(json["payload_bytes"]),
                exchange: json["exchange"] as? String ?? "", routingKey: json["routing_key"] as? String ?? "",
                redelivered: json["redelivered"] as? Bool ?? false, remaining: Self.int(json["message_count"]), properties: properties
            )
        }
    }

    /// Publishes a text message; whether any queue got it.
    public func publish(exchange: String, vhost: String, routingKey: String, payload: String, contentType: String?, headers: [String: String]) async throws -> Bool {
        var properties: [String: Any] = ["delivery_mode": 2]
        if let contentType, !contentType.isEmpty { properties["content_type"] = contentType }
        if !headers.isEmpty { properties["headers"] = headers }
        let body: [String: Any] = ["properties": properties, "routing_key": routingKey, "payload": payload, "payload_encoding": "string"]
        let json = try await object(try await request("POST", "/api/exchanges/\(Self.segment(vhost))/\(Self.exchangeSegment(exchange))/publish", json: body))
        return json["routed"] as? Bool ?? false
    }

    /// Drops every ready message of the queue.
    public func purge(queue name: String, vhost: String) async throws {
        _ = try await request("DELETE", "/api/queues/\(Self.segment(vhost))/\(Self.segment(name))/contents")
    }

    // MARK: - HTTP

    /// The default exchange's name in paths.
    static func exchangeSegment(_ name: String) -> String { name.isEmpty ? "amq.default" : segment(name) }

    private func request(_ method: String, _ path: String, json: [String: Any]? = nil) async throws -> Data {
        guard let url = URL(string: connection.url.absoluteString + path) else { throw RabbitFailure(status: 0, reason: path) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credentials = Data("\(connection.user):\(connection.password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        // No Accept header: RabbitMQ answers a purge that asks for JSON with 406.
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap { $0["reason"] as? String }
            throw RabbitFailure(status: status, reason: reason ?? String(decoding: data.prefix(300), as: UTF8.self))
        }
        return data
    }

    private func object(_ data: Data) async throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RabbitFailure(status: 200, reason: "not an object") }
        return json
    }

    private func array(_ data: Data) async throws -> [[String: Any]] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw RabbitFailure(status: 200, reason: "not a list") }
        return json
    }

    // MARK: - JSON

    static func queue(_ json: [String: Any]) -> RabbitQueue {
        let stats = json["message_stats"] as? [String: Any] ?? [:]
        return RabbitQueue(
            name: json["name"] as? String ?? "", vhost: json["vhost"] as? String ?? "/",
            type: json["type"] as? String ?? "classic", state: json["state"] as? String ?? "",
            ready: int(json["messages_ready"]), unacked: int(json["messages_unacknowledged"]), messages: int(json["messages"]),
            consumers: int(json["consumers"]),
            publishRate: rate(stats["publish_details"]), deliverRate: rate(stats["deliver_get_details"]),
            durable: json["durable"] as? Bool ?? false, autoDelete: json["auto_delete"] as? Bool ?? false,
            exclusive: json["exclusive"] as? Bool ?? false, arguments: texts(json["arguments"]), node: json["node"] as? String ?? ""
        )
    }

    static func binding(_ json: [String: Any]) -> RabbitBinding {
        RabbitBinding(
            source: json["source"] as? String ?? "", destination: json["destination"] as? String ?? "",
            destinationType: json["destination_type"] as? String ?? "", routingKey: json["routing_key"] as? String ?? "",
            propertiesKey: json["properties_key"] as? String ?? ""
        )
    }

    static func int(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }

    static func rate(_ value: Any?) -> Double { ((value as? [String: Any])?["rate"] as? NSNumber)?.doubleValue ?? 0 }

    /// A JSON object's values as text: strings as they are, the rest as JSON.
    static func texts(_ value: Any?) -> [String: String] {
        guard let object = value as? [String: Any] else { return [:] }
        return object.reduce(into: [:]) { texts, pair in
            if let string = pair.value as? String {
                texts[pair.key] = string
            } else if let number = pair.value as? NSNumber {
                texts[pair.key] = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
            } else if JSONSerialization.isValidJSONObject(pair.value),
                      let data = try? JSONSerialization.data(withJSONObject: pair.value, options: [.sortedKeys]) {
                texts[pair.key] = String(decoding: data, as: UTF8.self)
            }
        }
    }
}
