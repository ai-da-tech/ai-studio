import Foundation
import Kafka
import MCP

/// AI Studio's own Kafka MCP server's tools, over the native Kafka client: the cluster, topics, messages, consumer
/// groups with lag, and — only when the server is allowed writes — producing a message.
public struct KafkaTools: Sendable {
    let client: KafkaClient
    let allowsWrites: Bool

    public init(connection: KafkaConnection, allowsWrites: Bool) {
        client = KafkaClient(connection)
        self.allowsWrites = allowsWrites
    }

    public var tools: [Tool] {
        var tools = [
            Tool(
                name: "kafka_cluster", description: "The Kafka cluster: its id, controller and brokers (node, host, port, rack).",
                inputSchema: Self.schema([:]), annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "kafka_list_topics",
                description: "Topics with their partition count, replication factor, messages held now and under-replicated partitions.",
                inputSchema: Self.schema([
                    "filter": .object(["type": "string", "description": "Only topics whose name contains this, any case."]),
                    "include_internal": .object(["type": "boolean", "description": "Also Kafka's own topics such as __consumer_offsets."]),
                ]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "kafka_describe_topic",
                description: "A topic's partitions (leader, replicas, in-sync replicas, earliest and latest offsets) and the configuration set on it.",
                inputSchema: Self.schema(["topic": .object(["type": "string"])], required: ["topic"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "kafka_read_messages",
                description: """
                Reads messages of a topic without joining any consumer group, so no offsets are committed. From the newest \
                (default), the oldest, an offset or a time; all partitions or one. Values that are UTF-8 come as text, others \
                as base64. Batches compressed with zstd can't be read yet and are counted instead.
                """,
                inputSchema: Self.schema([
                    "topic": .object(["type": "string"]),
                    "from": .object(["type": "string", "enum": ["newest", "oldest", "offset", "time"]]),
                    "offset": .object(["type": "integer", "description": "With from=offset."]),
                    "time": .object(["type": "string", "description": "With from=time: ISO 8601, such as 2026-12-07T10:00:00Z."]),
                    "partition": .object(["type": "integer", "description": "Only this partition."]),
                    "limit": .object(["type": "integer", "description": "At most this many, up to 500; 20 by default."]),
                ], required: ["topic"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "kafka_list_groups", description: "Consumer groups and their protocol type.",
                inputSchema: Self.schema([:]), annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "kafka_describe_group",
                description: "A consumer group: state, members with their assigned partitions, and committed offset, latest offset and lag per partition.",
                inputSchema: Self.schema(["group": .object(["type": "string"])], required: ["group"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
        ]
        if allowsWrites {
            tools.append(Tool(
                name: "kafka_produce",
                description: "Writes one message to a topic; every consumer of the topic will read it. The partition follows the key as Kafka's Java client picks it, unless given.",
                inputSchema: Self.schema([
                    "topic": .object(["type": "string"]),
                    "value": .object(["type": "string"]),
                    "key": .object(["type": "string"]),
                    "partition": .object(["type": "integer"]),
                    "headers": .object(["type": "object", "additionalProperties": .object(["type": "string"])]),
                ], required: ["topic", "value"]),
                annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
            ))
        }
        return tools
    }

    static func schema(_ properties: [String: Value], required: [String] = []) -> Value {
        var schema: [String: Value] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    /// A tool's answer as JSON text, or the error.
    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let data = try JSONSerialization.data(withJSONObject: answer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return CallTool.Result(content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        func text(_ key: String) -> String? { arguments[key]?.stringValue }
        func integer(_ key: String) -> Int? { arguments[key]?.intValue ?? arguments[key]?.doubleValue.map { Int($0) } ?? arguments[key]?.stringValue.flatMap { Int($0) } }
        func topic() async throws -> KafkaTopic {
            guard let name = text("topic"), !name.isEmpty else { throw Problem("Give the topic.") }
            guard let topic = try await client.cluster().topics.first(where: { $0.name == name }) else { throw Problem("There's no topic \(name).") }
            return topic
        }

        switch name {
        case "kafka_cluster":
            let cluster = try await client.cluster()
            return [
                "cluster_id": cluster.id ?? NSNull(), "controller": cluster.controller, "topics": cluster.topics.count,
                "brokers": cluster.brokers.map { ["node": $0.node, "host": $0.host, "port": $0.port, "rack": $0.rack ?? NSNull()] as [String: Any] },
            ] as [String: Any]

        case "kafka_list_topics":
            let filter = text("filter") ?? ""
            let includeInternal = arguments["include_internal"]?.boolValue ?? false
            let topics = try await client.cluster().topics.filter { topic in
                (includeInternal || !(topic.isInternal || topic.name.hasPrefix("__"))) && (filter.isEmpty || topic.name.localizedCaseInsensitiveContains(filter))
            }
            let held = try await client.offsets(of: topics)
            return topics.map { topic in
                [
                    "name": topic.name, "partitions": topic.partitions.count, "replication": topic.replication,
                    "messages": held[topic.name]?.values.reduce(0) { $0 + $1.count } ?? 0, "under_replicated_partitions": topic.underReplicated,
                ] as [String: Any]
            }

        case "kafka_describe_topic":
            let topic = try await topic()
            let held = try await client.offsets(of: [topic])[topic.name] ?? [:]
            let configuration = try await client.configuration(of: topic.name).filter(\.isOverride)
            return [
                "name": topic.name, "internal": topic.isInternal,
                "partitions": topic.partitions.map { partition in
                    [
                        "partition": partition.index, "leader": partition.leader, "replicas": partition.replicas, "in_sync": partition.inSync,
                        "earliest_offset": held[partition.index]?.earliest ?? NSNull(), "latest_offset": held[partition.index]?.latest ?? NSNull(),
                    ] as [String: Any]
                },
                "configuration_set_on_topic": Dictionary(uniqueKeysWithValues: configuration.map { ($0.name, $0.isSensitive ? "(sensitive)" : $0.value ?? "") }),
            ] as [String: Any]

        case "kafka_read_messages":
            let topic = try await topic()
            let limit = min(max(integer("limit") ?? 20, 1), 500)
            let start: KafkaStart
            switch text("from") ?? "newest" {
            case "oldest": start = .oldest
            case "offset":
                guard let offset = integer("offset") else { throw Problem("from=offset needs the offset.") }
                start = .offset(Int64(offset))
            case "time":
                guard let time = text("time"), let date = Self.date(time) else { throw Problem("from=time needs the time in ISO 8601.") }
                start = .time(date)
            default: start = .newest
            }
            let read = try await client.read(topic, partition: integer("partition").map { Int32($0) }, from: start, limit: limit)
            var answer: [String: Any] = ["messages": read.records.map(Self.message)]
            if read.unread > 0 { answer["not_read"] = "\(read.unread) messages in batches compressed with \(read.unreadReasons.joined(separator: ", ")), which this server doesn't read yet." }
            return answer

        case "kafka_list_groups":
            return try await client.groups().map { ["group": $0.name, "protocol_type": $0.protocolType] }

        case "kafka_describe_group":
            guard let name = text("group"), !name.isEmpty else { throw Problem("Give the group.") }
            let group = try await client.group(name)
            let topics = try await client.cluster().topics.filter { group.committed[$0.name] != nil }
            let held = try await client.offsets(of: topics)
            var total: Int64 = 0
            let partitions = group.committed.keys.sorted().flatMap { topic in
                (group.committed[topic] ?? [:]).keys.sorted().map { partition -> [String: Any] in
                    let committed = group.committed[topic]?[partition] ?? 0
                    let latest = held[topic]?[partition]?.latest
                    let lag = latest.map { max($0 - committed, 0) }
                    total += lag ?? 0
                    return ["topic": topic, "partition": partition, "committed": committed, "latest": latest ?? NSNull(), "lag": lag ?? NSNull()]
                }
            }
            return [
                "group": name, "state": group.state, "protocol_type": group.protocolType, "assignor": group.assignor, "total_lag": total,
                "members": group.members.map { ["client_id": $0.clientID, "host": $0.host, "assigned": $0.assignment.mapValues { $0.sorted() }] as [String: Any] },
                "partitions": partitions,
            ] as [String: Any]

        case "kafka_produce":
            guard allowsWrites else { throw Problem("This server isn't allowed to write; turn on Allow producing in the project's Kafka server.") }
            let topic = try await topic()
            guard let value = text("value") else { throw Problem("Give the value.") }
            let headers = (arguments["headers"]?.objectValue ?? [:]).keys.sorted().map { key in
                KafkaHeader(key: key, value: arguments["headers"]?.objectValue?[key]?.stringValue.map { Data($0.utf8) })
            }
            let written = try await client.produce(
                topic, partition: integer("partition").map { Int32($0) }, key: text("key").map { Data($0.utf8) }, value: Data(value.utf8), headers: headers
            )
            return ["topic": topic.name, "partition": written.partition, "offset": written.offset]

        default:
            throw Problem("No tool \(name).")
        }
    }

    static func message(_ record: KafkaRecord) -> [String: Any] {
        var message: [String: Any] = [
            "partition": record.partition, "offset": record.offset,
            "timestamp": record.timestamp.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)),
            "key": record.key.map(payload) ?? NSNull(), "value": record.value.map(payload) ?? NSNull(),
        ]
        if !record.headers.isEmpty {
            message["headers"] = Dictionary(record.headers.map { ($0.key, $0.value.map(payload) ?? NSNull()) as (String, Any) }) { first, _ in first }
        }
        return message
    }

    /// Text when it is UTF-8 without NULs; base64 otherwise, marked.
    static func payload(_ data: Data) -> Any {
        if !data.contains(0), let text = String(data: data, encoding: .utf8) {
            if text.count > 20_000 { return String(text.prefix(20_000)) + "… (\(data.count) bytes)" }
            return text
        }
        return ["base64": data.prefix(15_000).base64EncodedString(), "bytes": data.count] as [String: Any]
    }

    static func date(_ text: String) -> Date? {
        if let date = try? Date(text, strategy: .iso8601) { return date }
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
        return try? Date(text, strategy: Date.ISO8601FormatStyle().year().month().day())
    }

    public func close() async { await client.close() }
}

/// The MCP servers built into AI Studio, served on stdin and stdout: `AIStudio mcp kafka`.
public enum StudioServers {
    public static func run(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) async -> Int32 {
        guard let kind = arguments.first else {
            FileHandle.standardError.write(Data("Which server? kafka\n".utf8))
            return 2
        }
        switch kind {
        case "kafka":
            guard let connection = KafkaConnection.from(environment: environment, arguments: Array(arguments.dropFirst())) else {
                FileHandle.standardError.write(Data("Set BOOTSTRAP_SERVERS (host:port, comma-separated).\n".utf8))
                return 2
            }
            let tools = KafkaTools(connection: connection, allowsWrites: environment["KAFKA_ALLOW_WRITES"]?.lowercased() == "true")
            let server = Server(
                name: "ai-studio-kafka", version: "1.0",
                instructions: "Kafka through AI Studio: topics, messages, consumer groups and lag. Reading never commits offsets.",
                capabilities: .init(tools: .init(listChanged: false))
            )
            await server.withMethodHandler(ListTools.self) { _ in ListTools.Result(tools: tools.tools) }
            await server.withMethodHandler(CallTool.self) { params in await tools.call(params.name, params.arguments ?? [:]) }
            do {
                try await server.start(transport: StdioTransport())
                await server.waitUntilCompleted()
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                return 1
            }
            await tools.close()
            return 0
        default:
            FileHandle.standardError.write(Data("No built-in server \(kind).\n".utf8))
            return 2
        }
    }
}
