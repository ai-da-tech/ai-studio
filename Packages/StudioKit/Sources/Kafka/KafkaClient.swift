import Foundation

/// How to reach a Kafka cluster: its bootstrap brokers and how it signs in.
public struct KafkaConnection: Hashable, Sendable {
    public enum Security: String, Sendable {
        case plaintext = "PLAINTEXT", ssl = "SSL", saslPlaintext = "SASL_PLAINTEXT", saslSSL = "SASL_SSL"

        var usesTLS: Bool { self == .ssl || self == .saslSSL }
        var usesSASL: Bool { self == .saslPlaintext || self == .saslSSL }
    }

    public enum Mechanism: String, Sendable {
        case plain = "PLAIN", scramSHA256 = "SCRAM-SHA-256", scramSHA512 = "SCRAM-SHA-512", oauthBearer = "OAUTHBEARER"
    }

    /// Where an OAUTHBEARER token comes from, named as librdkafka names it: an OAuth server's client-credentials
    /// grant (`sasl.oauthbearer.token.endpoint.url`, `.client.id`, `.client.secret`, `.scope`; the id and secret
    /// default to the user and password), an unsecured token for a development cluster
    /// (`sasl.oauthbearer.config` with `principal=…`), or else the password itself, as a token got elsewhere.
    /// `sasl.oauthbearer.extensions` (`logicalCluster=lkc-…,identityPoolId=pool-…` for Confluent Cloud) go along.
    public struct OAuth: Hashable, Sendable {
        public var tokenEndpoint: URL?
        public var clientID: String?
        public var clientSecret: String?
        public var scope: String?
        public var principal: String?
        public var extensions: [String: String]

        public init(tokenEndpoint: URL? = nil, clientID: String? = nil, clientSecret: String? = nil, scope: String? = nil,
                    principal: String? = nil, extensions: [String: String] = [:]) {
            self.tokenEndpoint = tokenEndpoint
            self.clientID = clientID
            self.clientSecret = clientSecret
            self.scope = scope
            self.principal = principal
            self.extensions = extensions
        }

        init(_ value: (String) -> String?) {
            func text(_ name: String) -> String? { value(name).flatMap { $0.isEmpty ? nil : $0 } }
            let config = Dictionary((text("sasl.oauthbearer.config") ?? "").split(separator: " ").compactMap { pair -> (String, String)? in
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }, uniquingKeysWith: { _, last in last })
            let extensions = Dictionary((text("sasl.oauthbearer.extensions") ?? "").split(separator: ",").compactMap { pair -> (String, String)? in
                let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }, uniquingKeysWith: { _, last in last })
            self.init(tokenEndpoint: text("sasl.oauthbearer.token.endpoint.url").flatMap(URL.init(string:)), clientID: text("sasl.oauthbearer.client.id"),
                      clientSecret: text("sasl.oauthbearer.client.secret"), scope: text("sasl.oauthbearer.scope") ?? config["scope"],
                      principal: config["principal"], extensions: extensions)
        }
    }

    /// TLS beyond the system's defaults: the cluster's own authority, a client certificate, no host-name check.
    /// Named as librdkafka names them; files are read when a broker is connected.
    public struct TLS: Hashable, Sendable {
        /// `ssl.ca.location`: PEM certificates of the authorities to trust instead of the system's.
        public var authorities: String?
        /// `ssl.certificate.location` and `ssl.key.location` (`ssl.key.password` when encrypted), PEM.
        public var certificate: String?
        public var key: String?
        public var keyPassword: String?
        /// `ssl.keystore.location` and `ssl.keystore.password`: PKCS#12.
        public var keystore: String?
        public var keystorePassword: String?
        /// `ssl.endpoint.identification.algorithm` set to `none`: the broker's name isn't checked.
        public var checksHostName = true

        public init(authorities: String? = nil, certificate: String? = nil, key: String? = nil, keyPassword: String? = nil,
                    keystore: String? = nil, keystorePassword: String? = nil, checksHostName: Bool = true) {
            self.authorities = authorities
            self.certificate = certificate
            self.key = key
            self.keyPassword = keyPassword
            self.keystore = keystore
            self.keystorePassword = keystorePassword
            self.checksHostName = checksHostName
        }

        /// From librdkafka-named settings.
        init(_ value: (String) -> String?) {
            func path(_ name: String) -> String? { value(name).flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath } }
            self.init(authorities: path("ssl.ca.location"), certificate: path("ssl.certificate.location"), key: path("ssl.key.location"),
                      keyPassword: value("ssl.key.password"), keystore: path("ssl.keystore.location"), keystorePassword: value("ssl.keystore.password"),
                      checksHostName: value("ssl.endpoint.identification.algorithm").map { !["none", ""].contains($0.lowercased()) } ?? true)
        }

        /// Settings that don't change what the system does by default.
        public var isDefault: Bool { self == TLS() }
    }

    public let brokers: [String]
    public let security: Security
    public let mechanism: Mechanism
    public let user: String
    public let password: String
    public let tls: TLS
    public let oauth: OAuth
    /// The schema registry the messages' schemas come from, if any.
    public let registry: KafkaSchemaRegistrySettings?

    public init(brokers: [String], security: Security, mechanism: Mechanism = .plain, user: String = "", password: String = "", tls: TLS = TLS(),
                oauth: OAuth = OAuth(), registry: KafkaSchemaRegistrySettings? = nil) {
        self.registry = registry
        self.brokers = brokers
        self.security = security
        self.mechanism = mechanism
        self.user = user
        self.password = password
        self.tls = tls
        self.oauth = oauth
    }

    /// The first bootstrap broker, for the sidebar.
    public var place: String { brokers.first.map { brokers.count > 1 ? "\($0) +\(brokers.count - 1)" : $0 } ?? "" }

    /// From the Kafka MCP server's settings: `BOOTSTRAP_SERVERS` with `KAFKA_API_KEY` and `KAFKA_API_SECRET` (SASL_SSL
    /// with PLAIN by default, as Confluent Cloud wants; `KAFKA_SECURITY_PROTOCOL` and `KAFKA_SASL_MECHANISM` say
    /// otherwise), or the first direct connection of an mcp-confluent `--config` YAML
    /// (`kafka.bootstrap_servers`, `kafka.auth`, and `security.protocol`, `sasl.mechanisms`, `sasl.username`,
    /// `sasl.password` among `kafka.extra_properties`; `${VAR}` filled from the environment). TLS settings come as
    /// `KAFKA_SSL_CA_LOCATION`, `KAFKA_SSL_CERTIFICATE_LOCATION`, `KAFKA_SSL_KEY_LOCATION`, `KAFKA_SSL_KEY_PASSWORD`,
    /// `KAFKA_SSL_KEYSTORE_LOCATION`, `KAFKA_SSL_KEYSTORE_PASSWORD`, `KAFKA_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM`, or
    /// as the same librdkafka properties (`ssl.ca.location`, …) among `kafka.extra_properties`; OAUTHBEARER's likewise
    /// (`KAFKA_SASL_OAUTHBEARER_TOKEN_ENDPOINT_URL`, … or `sasl.oauthbearer.token.endpoint.url`, …).
    public static func from(environment env: [String: String], arguments: [String], readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) -> KafkaConnection? {
        if let servers = env["BOOTSTRAP_SERVERS"], !servers.isEmpty {
            let key = env["KAFKA_API_KEY"] ?? ""
            let security = env["KAFKA_SECURITY_PROTOCOL"].flatMap { Security(rawValue: $0.uppercased()) } ?? (key.isEmpty ? .plaintext : .saslSSL)
            let mechanism = env["KAFKA_SASL_MECHANISM"].flatMap { Mechanism(rawValue: $0.uppercased()) } ?? .plain
            let named = { (name: String) in env["KAFKA_" + name.uppercased().replacingOccurrences(of: ".", with: "_")] }
            return KafkaConnection(brokers: list(servers), security: security, mechanism: mechanism, user: key, password: env["KAFKA_API_SECRET"] ?? "",
                                   tls: TLS(named), oauth: OAuth(named), registry: .from(environment: env))
        }
        guard let index = arguments.firstIndex(of: "--config"), arguments.indices.contains(index + 1) else { return nil }
        let path = (arguments[index + 1] as NSString).expandingTildeInPath
        guard let text = readFile(path) else { return nil }
        return fromConfig(text, environment: env)
    }

    static func fromConfig(_ text: String, environment env: [String: String]) -> KafkaConnection? {
        let values = KafkaYAML.firstConnection(text).mapValues { fill($0, env) }
        guard let servers = values["kafka.bootstrap_servers"], !servers.isEmpty else { return nil }
        let extra = { (name: String) in values["kafka.extra_properties.\(name)"] }
        let user = values["kafka.auth.key"] ?? values["kafka.auth.username"] ?? extra("sasl.username") ?? ""
        let password = values["kafka.auth.secret"] ?? values["kafka.auth.password"] ?? extra("sasl.password") ?? ""
        let security = extra("security.protocol").flatMap { Security(rawValue: $0.uppercased()) } ?? (user.isEmpty ? .plaintext : .saslSSL)
        let mechanism = extra("sasl.mechanisms").flatMap { Mechanism(rawValue: $0.uppercased()) }
            ?? extra("sasl.mechanism").flatMap { Mechanism(rawValue: $0.uppercased()) } ?? .plain
        return KafkaConnection(brokers: list(servers), security: security, mechanism: mechanism, user: user, password: password, tls: TLS(extra), oauth: OAuth(extra),
                               registry: .from(environment: env))
    }

    private static func list(_ servers: String) -> [String] {
        servers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func fill(_ value: String, _ env: [String: String]) -> String {
        var result = value
        while let start = result.range(of: "${"), let end = result.range(of: "}", range: start.upperBound..<result.endIndex) {
            let name = String(result[start.upperBound..<end.lowerBound])
            result.replaceSubrange(start.lowerBound..<end.upperBound, with: env[name] ?? ProcessInfo.processInfo.environment[name] ?? "")
        }
        return result
    }
}

/// Just enough YAML for mcp-confluent's config: nested maps of scalars, read as dotted paths under the first
/// entry of `connections`.
enum KafkaYAML {
    static func firstConnection(_ text: String) -> [String: String] {
        var path: [(indent: Int, key: String)] = []
        var values: [String: String] = [:]
        var connection: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let indent = line.prefix { $0 == " " }.count
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            while let last = path.last, last.indent >= indent { path.removeLast() }
            path.append((indent, key))
            let keys = path.map(\.key)
            guard keys.first == "connections", keys.count >= 2 else { continue }
            if connection == nil { connection = keys[1] }
            guard keys[1] == connection, keys.count > 2, !value.isEmpty else { continue }
            values[keys.dropFirst(2).joined(separator: ".")] = value
        }
        return values
    }
}

public struct KafkaBrokerInfo: Identifiable, Hashable, Sendable {
    public var id: Int32 { node }
    public let node: Int32
    public let host: String
    public let port: Int32
    public let rack: String?
}

public struct KafkaPartition: Identifiable, Hashable, Sendable {
    public var id: Int32 { index }
    public let index: Int32
    public let leader: Int32
    public let replicas: [Int32]
    public let inSync: [Int32]
    public let offline: [Int32]
    public let error: Int16
}

public struct KafkaTopic: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let isInternal: Bool
    public let partitions: [KafkaPartition]
    public let error: Int16

    public var replication: Int { partitions.map(\.replicas.count).max() ?? 0 }
    /// Partitions whose replicas aren't all in sync.
    public var underReplicated: Int { partitions.filter { $0.inSync.count < $0.replicas.count }.count }
}

public struct KafkaCluster: Sendable {
    public let id: String?
    public let controller: Int32
    public let brokers: [KafkaBrokerInfo]
    public let topics: [KafkaTopic]
}

/// A partition's first and next offsets: what it holds now.
public struct KafkaOffsets: Hashable, Sendable {
    public let earliest: Int64
    public let latest: Int64
    public var count: Int64 { max(latest - earliest, 0) }
}

public enum KafkaStart: Hashable, Sendable {
    case newest, oldest
    case offset(Int64)
    case time(Date)
}

public struct KafkaRead: Sendable {
    public let records: [KafkaRecord]
    /// Batches skipped — zstd, an old format — and how many messages they held.
    public let unread: Int
    public let unreadReasons: [String]
}

public struct KafkaGroupSummary: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let protocolType: String
}

public struct KafkaMember: Identifiable, Hashable, Sendable {
    public var id: String { memberID }
    public let memberID: String
    public let clientID: String
    public let host: String
    /// Topic → partitions the member was given.
    public let assignment: [String: [Int32]]
}

public struct KafkaGroup: Sendable {
    public let name: String
    public let state: String
    public let protocolType: String
    public let assignor: String
    public let members: [KafkaMember]
    /// Committed offsets by topic and partition.
    public let committed: [String: [Int32: Int64]]
}

public struct KafkaConfigEntry: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let value: String?
    public let isSensitive: Bool
    public let isReadOnly: Bool
    /// Set on the topic itself rather than inherited.
    public let isOverride: Bool
}

/// A Kafka cluster through its own protocol — no library: metadata, offsets, messages read from any point,
/// consumer groups with their committed offsets, topic configuration, and a message produced.
public actor KafkaClient {
    public let connection: KafkaConnection
    private var bootstrap: KafkaBroker?
    private var nodes: [Int32: KafkaBroker] = [:]
    private var known: [Int32: KafkaBrokerInfo] = [:]
    private var leaders: [String: [Int32: Int32]] = [:]
    private let registry: KafkaSchemaRegistry?

    public init(_ connection: KafkaConnection) {
        self.connection = connection
        registry = connection.registry.map(KafkaSchemaRegistry.init)
    }

    /// A key or value read with the schema registry's schema it was written with; nil when there's no registry or
    /// the bytes aren't in Confluent's wire format.
    public func schemaDecoded(_ data: Data?) async -> Result<KafkaDecoded, KafkaFailure>? {
        guard let registry, let data, KafkaSchemaRegistry.isFramed(data) else { return nil }
        do {
            return try await registry.decode(data).map { .success($0) }
        } catch let failure as KafkaFailure {
            return .failure(failure)
        } catch {
            return .failure(KafkaFailure(message: error.localizedDescription))
        }
    }

    public func close() {
        if let bootstrap { Task { await bootstrap.close() } }
        for broker in nodes.values { Task { await broker.close() } }
        bootstrap = nil
        nodes = [:]
    }

    // MARK: - Brokers

    private func anyBroker() async throws -> KafkaBroker {
        if let bootstrap { return bootstrap }
        var failures: [String] = []
        for address in connection.brokers {
            let (host, port) = Self.split(address)
            let broker = KafkaBroker(host: host, port: port, settings: connection)
            do {
                _ = try await broker.request(18, version: 0, Data(), timeout: .seconds(15)) // ApiVersions, to see it answers
                bootstrap = broker
                return broker
            } catch {
                failures.append("\(address): \(error.localizedDescription)")
            }
        }
        throw KafkaFailure(message: failures.isEmpty ? "No brokers to connect to." : failures.joined(separator: "\n"))
    }

    private func broker(_ node: Int32) async throws -> KafkaBroker {
        if let broker = nodes[node] { return broker }
        if known[node] == nil { _ = try await cluster() }
        guard let info = known[node] else { throw KafkaFailure(message: "Broker \(node) isn't in the cluster's list.") }
        let broker = KafkaBroker(host: info.host, port: Int(info.port), settings: connection)
        nodes[node] = broker
        return broker
    }

    static func split(_ address: String) -> (String, Int) {
        var text = address
        if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
        guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]) else { return (text, 9092) }
        return (String(text[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port)
    }

    // MARK: - Metadata

    /// Brokers and every topic with its partitions (Metadata v7).
    public func cluster() async throws -> KafkaCluster {
        var body = KafkaWriter()
        body.nullArray()
        body.bool(false)
        var reader = try await anyBroker().request(3, version: 7, body.data)
        _ = try reader.int32()
        let brokers = try reader.array { reader in
            KafkaBrokerInfo(node: try reader.int32(), host: try reader.string(), port: try reader.int32(), rack: try reader.nullableString())
        }
        let id = try reader.nullableString()
        let controller = try reader.int32()
        let topics = try reader.array { reader in
            let error = try reader.int16()
            let name = try reader.string()
            let isInternal = try reader.bool()
            let partitions = try reader.array { reader in
                let error = try reader.int16()
                let index = try reader.int32()
                let leader = try reader.int32()
                _ = try reader.int32()
                return KafkaPartition(
                    index: index, leader: leader, replicas: try reader.array { try $0.int32() },
                    inSync: try reader.array { try $0.int32() }, offline: try reader.array { try $0.int32() }, error: error
                )
            }
            return KafkaTopic(name: name, isInternal: isInternal, partitions: partitions.sorted { $0.index < $1.index }, error: error)
        }
        for broker in brokers { known[broker.node] = broker }
        for topic in topics { leaders[topic.name] = Dictionary(uniqueKeysWithValues: topic.partitions.map { ($0.index, $0.leader) }) }
        return KafkaCluster(id: id, controller: controller, brokers: brokers.sorted { $0.node < $1.node }, topics: topics.sorted { $0.name < $1.name })
    }

    private func leader(_ topic: String, _ partition: Int32) async throws -> Int32 {
        if leaders[topic]?[partition] == nil { _ = try await cluster() }
        guard let leader = leaders[topic]?[partition], leader >= 0 else {
            throw KafkaFailure(message: "Partition \(partition) of \(topic) has no leader.")
        }
        return leader
    }

    /// Partitions grouped by their leaders.
    private func byLeader(_ partitions: [(topic: String, partition: Int32)]) async throws -> [Int32: [(topic: String, partition: Int32)]] {
        var grouped: [Int32: [(topic: String, partition: Int32)]] = [:]
        for item in partitions { grouped[try await leader(item.topic, item.partition), default: []].append(item) }
        return grouped
    }

    // MARK: - Offsets

    /// Each partition's offset at a time (ListOffsets v2): -2 the earliest, -1 the next to be written, or the
    /// first at or after a timestamp in milliseconds (-1 when none is).
    private func offsets(_ partitions: [(topic: String, partition: Int32)], at time: Int64) async throws -> [String: [Int32: Int64]] {
        var result: [String: [Int32: Int64]] = [:]
        for (node, items) in try await byLeader(partitions) {
            let topics = Dictionary(grouping: items, by: \.topic)
            var body = KafkaWriter()
            body.int32(-1)
            body.int8(0)
            body.array(Array(topics.keys)) { writer, topic in
                writer.string(topic)
                writer.array(topics[topic] ?? []) { writer, item in
                    writer.int32(item.partition)
                    writer.int64(time)
                }
            }
            var reader = try await broker(node).request(2, version: 2, body.data)
            _ = try reader.int32()
            let answered = try reader.array { reader in
                let name = try reader.string()
                let partitions = try reader.array { reader in
                    (try reader.int32(), try reader.int16(), try reader.int64(), try reader.int64())
                }
                return (name, partitions)
            }
            for (name, partitions) in answered {
                for (index, error, _, offset) in partitions {
                    if error == 6 || error == 5 { leaders[name] = nil }
                    guard error == 0 else { throw KafkaFailure(code: error, about: "\(name) [\(index)]") }
                    result[name, default: [:]][index] = offset
                }
            }
        }
        return result
    }

    /// What each partition of these topics holds now.
    public func offsets(of topics: [KafkaTopic]) async throws -> [String: [Int32: KafkaOffsets]] {
        let partitions = topics.flatMap { topic in topic.partitions.filter { $0.leader >= 0 }.map { (topic: topic.name, partition: $0.index) } }
        guard !partitions.isEmpty else { return [:] }
        let earliest = try await offsets(partitions, at: -2)
        let latest = try await offsets(partitions, at: -1)
        var result: [String: [Int32: KafkaOffsets]] = [:]
        for item in partitions {
            guard let first = earliest[item.topic]?[item.partition], let next = latest[item.topic]?[item.partition] else { continue }
            result[item.topic, default: [:]][item.partition] = KafkaOffsets(earliest: first, latest: next)
        }
        return result
    }

    // MARK: - Messages

    /// Up to `limit` messages of a topic (or one partition of it) from a starting point: the newest ones, the
    /// oldest, from an offset, or from a time. Newest come newest first; the others in time order.
    public func read(_ topic: KafkaTopic, partition only: Int32? = nil, from start: KafkaStart, limit: Int) async throws -> KafkaRead {
        let partitions = topic.partitions.filter { $0.leader >= 0 && (only == nil || $0.index == only) }.map(\.index)
        guard !partitions.isEmpty else { return KafkaRead(records: [], unread: 0, unreadReasons: []) }
        let held = try await offsets(of: [topic])[topic.name] ?? [:]
        let share = max(1, (limit + partitions.count - 1) / partitions.count)
        var position: [Int32: Int64] = [:]
        var end: [Int32: Int64] = [:]
        switch start {
        case .time(let date):
            let found = try await offsets(partitions.map { (topic: topic.name, partition: $0) }, at: Int64(date.timeIntervalSince1970 * 1000))
            for partition in partitions {
                guard let range = held[partition] else { continue }
                let offset = found[topic.name]?[partition] ?? -1
                position[partition] = offset < 0 ? range.latest : offset
            }
        default:
            for partition in partitions {
                guard let range = held[partition] else { continue }
                switch start {
                case .newest: position[partition] = max(range.earliest, range.latest - Int64(share))
                case .oldest: position[partition] = range.earliest
                case .offset(let offset): position[partition] = min(max(offset, range.earliest), range.latest)
                case .time: break
                }
            }
        }
        for partition in partitions { end[partition] = held[partition]?.latest }

        var collected: [Int32: [KafkaRecord]] = [:]
        var unread = 0
        var reasons: Set<String> = []
        let quota = start == .newest ? share : limit
        for _ in 0..<40 {
            let pending = partitions.filter { partition in
                guard let at = position[partition], let stop = end[partition] else { return false }
                return at < stop && (collected[partition]?.count ?? 0) < quota
            }
            guard !pending.isEmpty, collected.values.reduce(0, { $0 + $1.count }) < limit || start == .newest else { break }
            var progressed = false
            for (node, items) in try await byLeader(pending.map { (topic: topic.name, partition: $0) }) {
                var body = KafkaWriter()
                body.int32(-1)
                body.int32(250)
                body.int32(1)
                body.int32(8 * 1024 * 1024)
                body.int8(0)
                body.array([topic.name]) { writer, name in
                    writer.string(name)
                    writer.array(items) { writer, item in
                        writer.int32(item.partition)
                        writer.int64(position[item.partition] ?? 0)
                        writer.int32(1024 * 1024)
                    }
                }
                var reader = try await broker(node).request(1, version: 4, body.data)
                _ = try reader.int32()
                let answered = try reader.array { reader in
                    _ = try reader.string()
                    return try reader.array { reader in
                        let index = try reader.int32()
                        let error = try reader.int16()
                        _ = try reader.int64()
                        _ = try reader.int64()
                        _ = try reader.array { reader in (try reader.int64(), try reader.int64()) }
                        return (index, error, try reader.bytes() ?? Data())
                    }
                }
                for (index, error, records) in answered.flatMap({ $0 }) {
                    if error == 6 || error == 5 { leaders[topic.name] = nil; continue }
                    guard error == 0 else { throw KafkaFailure(code: error, about: "\(topic.name) [\(index)]") }
                    let set = try KafkaRecordBatch.decode(records, partition: index)
                    let from = position[index] ?? 0
                    let fresh = set.records.filter { $0.offset >= from && $0.offset < (end[index] ?? .max) }
                    collected[index, default: []] += fresh
                    for skipped in set.unread where skipped.offset >= from {
                        unread += skipped.count
                        reasons.insert(skipped.reason)
                    }
                    if let next = set.next, next > from {
                        position[index] = next
                        progressed = true
                    }
                }
            }
            if !progressed { break }
        }
        let all = collected.values.flatMap { start == .newest ? Array($0.suffix(share)) : Array($0.prefix(quota)) }
        let ordered = start == .newest
            ? Array(all.sorted { ($0.timestamp, $0.offset) > ($1.timestamp, $1.offset) }.prefix(limit))
            : Array(all.sorted { ($0.timestamp, $0.offset) < ($1.timestamp, $1.offset) }.prefix(limit))
        return KafkaRead(records: ordered, unread: unread, unreadReasons: reasons.sorted())
    }

    /// Writes one message (Produce v3, all in-sync replicas acknowledging); to the key's partition as the Java
    /// client picks it, or a random one without a key. Returns the partition and offset.
    public func produce(_ topic: KafkaTopic, partition chosen: Int32? = nil, key: Data?, value: Data?, headers: [KafkaHeader]) async throws -> (partition: Int32, offset: Int64) {
        let count = topic.partitions.count
        guard count > 0 else { throw KafkaFailure(message: "\(topic.name) has no partitions.") }
        let partition = chosen ?? key.map { Murmur2.partition(for: $0, count: count) } ?? Int32.random(in: 0..<Int32(count))
        var body = KafkaWriter()
        body.nullableString(nil)
        body.int16(-1)
        body.int32(30_000)
        body.array([topic.name]) { writer, name in
            writer.string(name)
            writer.array([partition]) { writer, index in
                writer.int32(index)
                writer.bytes(KafkaRecordBatch.encode(key: key, value: value, headers: headers, timestamp: .now))
            }
        }
        var reader = try await broker(try await leader(topic.name, partition)).request(0, version: 3, body.data)
        let answered = try reader.array { reader in
            _ = try reader.string()
            return try reader.array { reader in (try reader.int32(), try reader.int16(), try reader.int64(), try reader.int64()) }
        }
        guard let (index, error, offset, _) = answered.first?.first else { throw KafkaFailure(message: "Kafka didn't say where the message went.") }
        if error == 6 || error == 5 { leaders[topic.name] = nil }
        guard error == 0 else { throw KafkaFailure(code: error, about: "\(topic.name) [\(index)]") }
        return (index, offset)
    }

    // MARK: - Groups

    /// Every consumer group, asked of every broker (ListGroups v1).
    public func groups() async throws -> [KafkaGroupSummary] {
        let cluster = try await cluster()
        var found: [String: KafkaGroupSummary] = [:]
        var failure: (any Error)?
        for info in cluster.brokers {
            do {
                var reader = try await broker(info.node).request(16, version: 1, Data())
                _ = try reader.int32()
                let error = try reader.int16()
                guard error == 0 else { throw KafkaFailure(code: error, about: "Groups on broker \(info.node)") }
                for group in try reader.array({ KafkaGroupSummary(name: try $0.string(), protocolType: try $0.string()) }) {
                    found[group.name] = group
                }
            } catch {
                failure = error
            }
        }
        if found.isEmpty, let failure { throw failure }
        return found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func coordinator(_ group: String) async throws -> KafkaBroker {
        var body = KafkaWriter()
        body.string(group)
        body.int8(0)
        var reader = try await anyBroker().request(10, version: 1, body.data)
        _ = try reader.int32()
        let error = try reader.int16()
        let message = try reader.nullableString()
        let node = try reader.int32()
        let host = try reader.string()
        let port = try reader.int32()
        guard error == 0 else { throw KafkaFailure(message: message ?? KafkaFailure(code: error, about: group).message) }
        if let broker = nodes[node] { return broker }
        let broker = KafkaBroker(host: host, port: Int(port), settings: connection)
        known[node] = KafkaBrokerInfo(node: node, host: host, port: port, rack: nil)
        nodes[node] = broker
        return broker
    }

    /// A group's state, members with what they were given, and its committed offsets (DescribeGroups v1,
    /// OffsetFetch v3).
    public func group(_ name: String) async throws -> KafkaGroup {
        let coordinator = try await coordinator(name)
        var body = KafkaWriter()
        body.array([name]) { $0.string($1) }
        var reader = try await coordinator.request(15, version: 1, body.data)
        _ = try reader.int32()
        let described = try reader.array { reader in
            let error = try reader.int16()
            _ = try reader.string()
            let state = try reader.string()
            let protocolType = try reader.string()
            let assignor = try reader.string()
            let members = try reader.array { reader in
                let id = try reader.string()
                let client = try reader.string()
                let host = try reader.string()
                _ = try reader.bytes()
                let assignment = try reader.bytes() ?? Data()
                return KafkaMember(memberID: id, clientID: client, host: host, assignment: protocolType == "consumer" ? Self.assignment(assignment) : [:])
            }
            return (error, state, protocolType, assignor, members)
        }

        var fetch = KafkaWriter()
        fetch.string(name)
        fetch.nullArray()
        var offsets = try await coordinator.request(9, version: 3, fetch.data)
        _ = try offsets.int32()
        var committed: [String: [Int32: Int64]] = [:]
        for (topic, partitions) in try offsets.array({ reader in
            let topic = try reader.string()
            let partitions = try reader.array { reader in
                let index = try reader.int32()
                let offset = try reader.int64()
                _ = try reader.nullableString()
                _ = try reader.int16()
                return (index, offset)
            }
            return (topic, partitions)
        }) {
            for (index, offset) in partitions where offset >= 0 { committed[topic, default: [:]][index] = offset }
        }
        let fetchError = try offsets.int16()
        if fetchError != 0, committed.isEmpty, described.first.map({ $0.0 != 0 }) ?? true {
            throw KafkaFailure(code: fetchError, about: name)
        }
        let first = described.first
        return KafkaGroup(
            name: name, state: first.map { $0.0 == 0 ? $0.1 : "" } ?? "", protocolType: first?.2 ?? "",
            assignor: first?.3 ?? "", members: first?.4 ?? [], committed: committed
        )
    }

    /// A consumer's assignment: version, then topics with their partitions.
    static func assignment(_ data: Data) -> [String: [Int32]] {
        var reader = KafkaReader(data)
        guard (try? reader.int16()) != nil,
              let topics = try? reader.array({ reader in (try reader.string(), try reader.array { try $0.int32() }) })
        else { return [:] }
        return Dictionary(topics, uniquingKeysWith: +)
    }

    // MARK: - Configuration

    /// A topic's configuration (DescribeConfigs v1), overrides marked.
    public func configuration(of topic: String) async throws -> [KafkaConfigEntry] {
        var body = KafkaWriter()
        body.array([topic]) { writer, name in
            writer.int8(2)
            writer.string(name)
            writer.nullArray()
        }
        body.bool(false)
        var reader = try await anyBroker().request(32, version: 1, body.data)
        _ = try reader.int32()
        let results = try reader.array { reader in
            let error = try reader.int16()
            let message = try reader.nullableString()
            _ = try reader.int8()
            _ = try reader.string()
            let entries = try reader.array { reader in
                let name = try reader.string()
                let value = try reader.nullableString()
                let readOnly = try reader.bool()
                let source = try reader.int8()
                let sensitive = try reader.bool()
                _ = try reader.array { reader in (try reader.string(), try reader.nullableString(), try reader.int8()) }
                return KafkaConfigEntry(name: name, value: value, isSensitive: sensitive, isReadOnly: readOnly, isOverride: source == 1)
            }
            return (error, message, entries)
        }
        guard let first = results.first else { return [] }
        guard first.0 == 0 else { throw KafkaFailure(message: first.1 ?? KafkaFailure(code: first.0, about: topic).message) }
        return first.2.sorted { $0.name < $1.name }
    }
}
