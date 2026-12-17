import Databases
import Foundation
import MCP

/// AI Studio's own Redis MCP server's tools, over the native RESP client of the Databases page: the server, keys by
/// pattern, a key's value whatever its type, the server's status, slow log and errors, and commands as typed in
/// redis-cli — those that only read always, the others only when the server is allowed writes.
public actor RedisTools {
    let connection: SQLConnection
    let allowsWrites: Bool
    private var session: RedisSession?

    public init(connection: SQLConnection, allowsWrites: Bool) {
        self.connection = connection
        self.allowsWrites = allowsWrites
    }

    nonisolated public var tools: [Tool] {
        let read = Tool.Annotations(readOnlyHint: true, openWorldHint: true)
        var tools = [
            Tool(name: "redis_info", description: "The server: version, keys in the database, memory used; or a whole INFO section such as clients, replication or keyspace.",
                 inputSchema: KafkaTools.schema(["section": .object(["type": "string"])]), annotations: read),
            Tool(
                name: "redis_scan", description: "Keys matching a glob pattern, with their type and time to live, walked with SCAN so the server isn't blocked.",
                inputSchema: KafkaTools.schema([
                    "pattern": .object(["type": "string", "description": "Such as user:* ; every key when empty."]),
                    "count": .object(["type": "integer", "description": "About this many keys, up to 1000; 100 by default."]),
                    "cursor": .object(["type": "string", "description": "Where an earlier scan stopped; 0 or empty to start."]),
                ]),
                annotations: read
            ),
            Tool(
                name: "redis_get", description: "A key's value whatever its type — string (JSON laid out), hash, list, set, sorted set with scores, stream entries — and its time to live.",
                inputSchema: KafkaTools.schema([
                    "key": .object(["type": "string"]),
                    "limit": .object(["type": "integer", "description": "At most this many elements, up to 1000; 100 by default."]),
                ], required: ["key"]),
                annotations: read
            ),
            Tool(
                name: "redis_command",
                description: "Runs a command that only reads, written as in redis-cli (HGETALL user:1, ZRANGE board 0 9 WITHSCORES, XINFO STREAM events); the reply as redis-cli prints it.",
                inputSchema: KafkaTools.schema(["command": .object(["type": "string"])], required: ["command"]),
                annotations: read
            ),
            Tool(
                name: "redis_status",
                description: """
                How the server is now: version, uptime, role with its replicas and their lag (or its master and the link), clients \
                against the maximum, memory used, peak and maximum with fragmentation, evictions, keyspace hit ratio, persistence \
                and operations per second.
                """,
                inputSchema: KafkaTools.schema([:]),
                annotations: read
            ),
            Tool(
                name: "redis_slowlog",
                description: "The slow log's commands of a period: the slowest with when, how long, the command and the client, and their totals by command name.",
                inputSchema: KafkaTools.schema(ToolPeriod.schema().merging([
                    "min_ms": .object(["type": "number", "description": "Only commands that took this long; all the slow log has by default."]),
                    "limit": .object(["type": "integer", "description": "Slowest commands, up to 100; 20 by default."]),
                ]) { $1 }),
                annotations: read
            ),
            Tool(
                name: "redis_errors",
                description: """
                What went wrong: error replies by kind (INFO errorstats), commands that failed or were refused, rejected connections, \
                evictions, failed saves and AOF writes, and latency events with whether the last was in the period.
                """,
                inputSchema: KafkaTools.schema(ToolPeriod.schema()),
                annotations: read
            ),
        ]
        if allowsWrites {
            tools.append(Tool(
                name: "redis_execute", description: "Runs any command, including those that change or delete data, written as in redis-cli.",
                inputSchema: KafkaTools.schema(["command": .object(["type": "string"])], required: ["command"]),
                annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
            ))
        }
        return tools
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let text = try ToolOutput.text(answer)
            return CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func connected() async throws -> RedisSession {
        if let session { return session }
        let session = RedisSession()
        _ = try await session.connect(connection)
        self.session = session
        return session
    }

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        func text(_ key: String) -> String { arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        func integer(_ key: String) -> Int? { arguments[key]?.intValue ?? arguments[key]?.doubleValue.map { Int($0) } }
        let session = try await connected()
        switch name {
        case "redis_info":
            if !text("section").isEmpty { return try await session.command("INFO \(text("section"))") }
            let info = try await session.info()
            return ["version": await session.version ?? NSNull(), "keys": info.keys, "memory": info.memory] as [String: Any]
        case "redis_scan":
            let cursor = text("cursor").isEmpty ? "0" : text("cursor")
            let scan = try await session.scan(pattern: text("pattern").isEmpty ? "*" : text("pattern"), cursor: cursor,
                                              count: min(1000, max(1, integer("count") ?? 100)))
            return [
                "keys": scan.keys.map { ["key": $0.key, "type": $0.type, "ttl_ms": $0.ttl < 0 ? NSNull() : $0.ttl] as [String: Any] },
                "next_cursor": scan.cursor == "0" ? NSNull() : scan.cursor,
            ] as [String: Any]
        case "redis_get":
            let key = text("key")
            guard !key.isEmpty else { throw KafkaTools.Problem("Give key.") }
            let value = try await session.value(of: key, limit: min(1000, max(1, integer("limit") ?? 100)))
            if value.type == "none" { throw KafkaTools.Problem("There's no key \(key).") }
            var answer: [String: Any] = ["key": value.key, "type": value.type, "size": value.size, "ttl_ms": value.ttl < 0 ? NSNull() : value.ttl]
            if let text = value.text { answer["value"] = text }
            if let pairs = value.pairs { answer["entries"] = pairs }
            if let items = value.items { answer["items"] = items }
            if value.truncated { answer["truncated"] = true }
            return answer
        case "redis_command":
            let line = text("command")
            guard RedisSession.readsOnly(line) else {
                throw KafkaTools.Problem(allowsWrites ? "\(line.split(separator: " ").first.map(String.init) ?? "That") may change data: use redis_execute."
                                                      : "This server is read-only, and \(line.split(separator: " ").first.map(String.init) ?? "that") may change data.")
            }
            return try await session.command(line)
        case "redis_status":
            return await health(session).status()
        case "redis_slowlog":
            let period = try ToolPeriod.parse(arguments)
            let options = try HealthShape.options(arguments, minMS: 0)
            return await health(session).slowlog(period, minMS: options.minMS, limit: options.limit)
        case "redis_errors":
            return await health(session).errors(try ToolPeriod.parse(arguments))
        case "redis_execute" where allowsWrites:
            return try await session.command(text("command"))
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    /// The server's state, read with commands that only read.
    private func health(_ session: RedisSession) async -> RedisHealth {
        RedisHealth(cluster: await session.isCluster) { command in try await session.call(command) }
    }

    public func close() async {
        await session?.close()
        session = nil
    }
}
