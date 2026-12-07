import Foundation

/// One Redis database over its own protocol, RESP, with TLS when the connection asks for it.
public actor RedisSession {
    public struct Info: Sendable {
        public let keys: Int
        public let memory: String
    }

    public struct Key: Sendable, Hashable, Identifiable {
        public let key: String
        public let type: String
        /// Milliseconds left; negative without an expiry.
        public let ttl: Int
        public var id: String { key }
    }

    public struct Scan: Sendable {
        /// "0" when the whole keyspace has been walked.
        public let cursor: String
        public let keys: [Key]
    }

    public struct Value: Sendable {
        public let key: String
        public let type: String
        public let ttl: Int
        /// Elements of a list, set, sorted set, hash or stream; a string's length.
        public let size: Int
        public let text: String?
        public let pairs: [[String]]?
        public let items: [String]?
        public let truncated: Bool
    }

    private var socket: DBSocket?
    /// Requests in turn: one's replies are read before the next is written.
    private var tail: Task<Void, Never>?
    public private(set) var version: String?

    public init() {}

    @discardableResult
    public func connect(_ connection: SQLConnection) async throws -> String {
        let socket = connection.ssl == true
            ? DBSocket(host: connection.host, port: connection.port ?? 6379, trust: try DBSocket.Trust(connection.tls))
            : DBSocket(host: connection.host, port: connection.port ?? 6379)
        if connection.ssl == true { await socket.startTLS() }
        self.socket = socket
        do {
            if !connection.password.isEmpty {
                try await call(connection.user.isEmpty ? ["AUTH", connection.password] : ["AUTH", connection.user, connection.password])
            }
            let database = connection.database.trimmingCharacters(in: .whitespaces)
            if !database.isEmpty, database != "0" { try await call(["SELECT", database]) }
            _ = try? await call(["CLIENT", "SETNAME", "ai-studio"])
            let info = try await call(["INFO", "server"]).string ?? ""
            let version = "Redis \(Self.field("redis_version", in: info) ?? "")"
            self.version = version
            return version
        } catch {
            await socket.close()
            self.socket = nil
            throw error
        }
    }

    public func close() async {
        await socket?.close()
        socket = nil
    }

    public func info() async throws -> Info {
        let replies = try await pipeline([["DBSIZE"], ["INFO", "memory"]])
        return Info(keys: Int(try Self.checked(replies[0]).integer ?? 0),
                    memory: Self.field("used_memory_human", in: try Self.checked(replies[1]).string ?? "") ?? "")
    }

    public func scan(pattern: String, cursor: String = "0", count: Int = 200) async throws -> Scan {
        let reply = try await call(["SCAN", cursor, "MATCH", pattern.isEmpty ? "*" : pattern, "COUNT", String(count)]).elements ?? []
        guard reply.count == 2 else { throw RedisError(message: "Redis answered SCAN with something unexpected.") }
        let names = (reply[1].elements ?? []).compactMap(\.string)
        let answers = names.isEmpty ? [] : try await pipeline(names.flatMap { [["TYPE", $0], ["PTTL", $0]] })
        let keys = names.enumerated().map { index, name in
            Key(key: name, type: answers[index * 2].string ?? "none", ttl: Int(answers[index * 2 + 1].integer ?? -1))
        }
        return Scan(cursor: reply[0].string ?? "0", keys: keys)
    }

    public func value(of key: String, limit: Int = 200) async throws -> Value {
        let head = try await pipeline([["TYPE", key], ["PTTL", key]])
        let type = try Self.checked(head[0]).string ?? "none"
        let ttl = Int(head[1].integer ?? -1)
        func value(size: Int, text: String? = nil, pairs: [[String]]? = nil, items: [String]? = nil, truncated: Bool) -> Value {
            Value(key: key, type: type, ttl: ttl, size: size, text: text, pairs: pairs, items: items, truncated: truncated)
        }
        func size(_ command: String) async throws -> Int { Int(try await call([command, key]).integer ?? 0) }
        let limitText = String(limit)
        switch type {
        case "string":
            let text = try await call(["GET", key]).string ?? ""
            let cut = text.count > 1_000_000
            return value(size: text.count, text: cut ? String(text.prefix(1_000_000)) : text, truncated: cut)
        case "hash":
            let count = try await size("HLEN")
            let scanned = try await call(["HSCAN", key, "0", "COUNT", limitText]).elements ?? []
            let flat = (scanned.last?.elements ?? []).compactMap(\.string)
            return value(size: count, pairs: Array(Self.pairs(flat).prefix(limit)), truncated: count > limit)
        case "list":
            let count = try await size("LLEN")
            let items = (try await call(["LRANGE", key, "0", String(limit - 1)]).elements ?? []).compactMap(\.string)
            return value(size: count, items: items, truncated: count > limit)
        case "set":
            let count = try await size("SCARD")
            let scanned = try await call(["SSCAN", key, "0", "COUNT", limitText]).elements ?? []
            let items = (scanned.last?.elements ?? []).compactMap(\.string)
            return value(size: count, items: Array(items.prefix(limit)), truncated: count > limit)
        case "zset":
            let count = try await size("ZCARD")
            let reply = try await call(["ZRANGE", key, "0", String(limit - 1), "WITHSCORES"]).elements ?? []
            // RESP3 pairs each member with its score; RESP2 gives them one after the other.
            let scored: [[String]] = if reply.first?.elements != nil {
                reply.compactMap { pair in pair.elements.flatMap { $0.count == 2 ? [$0[0].string ?? "", $0[1].string ?? ""] : nil } }
            } else {
                Self.pairs(reply.compactMap(\.string))
            }
            return value(size: count, pairs: scored, truncated: count > limit)
        case "stream":
            let count = try await size("XLEN")
            let entries = try await call(["XREVRANGE", key, "+", "-", "COUNT", limitText]).elements ?? []
            let pairs: [[String]] = entries.compactMap { entry in
                guard let parts = entry.elements, parts.count == 2, let id = parts[0].string else { return nil }
                let fields = Self.pairs((parts[1].elements ?? []).compactMap(\.string))
                return [id, Self.json(fields)]
            }
            return value(size: count, pairs: pairs, truncated: count > limit)
        default:
            // JSON and the other modules' types: what commands short of DUMP can say.
            if let text = try? await call(["JSON.GET", key]).string { return value(size: text.count, text: text, truncated: false) }
            return value(size: 0, text: "", truncated: false)
        }
    }

    /// A line as typed in redis-cli; its reply as redis-cli prints it.
    public func command(_ line: String) async throws -> String {
        let arguments = RESP.split(line)
        guard !arguments.isEmpty else { return "" }
        return RESP.format(try await call(arguments))
    }

    /// One command's reply; an error reply thrown.
    @discardableResult
    public func call(_ arguments: [String]) async throws -> RedisReply {
        try Self.checked(try await pipeline([arguments])[0])
    }

    /// Commands written together and their replies read in order, error replies among them.
    public func pipeline(_ commands: [[String]]) async throws -> [RedisReply] {
        guard let socket else { throw RedisError(message: "Not connected.") }
        let previous = tail
        let task = Task {
            _ = await previous?.value
            try await socket.write(commands.reduce(into: Data()) { $0.append(RESP.encode($1)) })
            var replies: [RedisReply] = []
            for _ in commands { replies.append(try await RESP.read(from: socket)) }
            return replies
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    /// Commands that only read go without asking.
    public static func readsOnly(_ line: String) -> Bool {
        let word = line.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() } ?? ""
        return reading.contains(word)
    }

    private static let reading: Set<String> = [
        "get", "mget", "strlen", "getrange", "exists", "type", "ttl", "pttl", "keys", "scan", "hget", "hmget", "hgetall", "hkeys", "hvals",
        "hlen", "hexists", "hscan", "lrange", "llen", "lindex", "smembers", "scard", "sismember", "sscan", "zrange", "zrangebyscore",
        "zrevrange", "zcard", "zscore", "zrank", "zscan", "xrange", "xrevrange", "xlen", "xinfo", "info", "dbsize", "ping", "memory",
        "object", "json.get", "ft.search", "ft.info", "ft._list", "time", "echo"
    ]

    static func checked(_ reply: RedisReply) throws -> RedisReply {
        if case .error(let message) = reply { throw RedisError(message: message) }
        return reply
    }

    static func field(_ name: String, in info: String) -> String? {
        info.split(whereSeparator: \.isNewline).lazy.compactMap { line -> String? in
            line.hasPrefix(name + ":") ? String(line.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) : nil
        }.first
    }

    static func pairs(_ flat: [String]) -> [[String]] {
        stride(from: 0, to: flat.count - 1, by: 2).map { [flat[$0], flat[$0 + 1]] }
    }

    /// A stream entry's fields as a JSON object, in their order.
    static func json(_ fields: [[String]]) -> String {
        func quote(_ text: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
            return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
        }
        return "{" + fields.map { "\(quote($0[0])):\(quote($0[1]))" }.joined(separator: ",") + "}"
    }
}
