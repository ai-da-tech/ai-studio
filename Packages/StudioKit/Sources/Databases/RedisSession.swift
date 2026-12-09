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
    /// Redis Cluster: a key's command goes where MOVED or ASK says, over a connection of its own to that node, and SCAN
    /// and the key count go over every master.
    public private(set) var isCluster = false
    /// A Redis Sentinel: no keys of its own, the masters it watches instead.
    public private(set) var isSentinel = false
    private var connection: SQLConnection?
    private var nodes: [String: RedisSession] = [:]

    public init() {}

    /// `cluster`: whether a cluster is followed past this node; false for the nodes it opens itself.
    @discardableResult
    public func connect(_ connection: SQLConnection, cluster: Bool = true) async throws -> String {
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
            self.connection = connection
            if cluster, Self.field("redis_mode", in: info) == "cluster" {
                isCluster = true
                return version + " · cluster"
            }
            if Self.field("redis_mode", in: info) == "sentinel" {
                isSentinel = true
                return version + " · sentinel"
            }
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
        for node in nodes.values { await node.close() }
        nodes = [:]
    }

    public func info() async throws -> Info {
        if isSentinel { return Info(keys: 0, memory: "") }
        if isCluster {
            // Each master holds its own slots' keys: the count is theirs together, the memory this node's.
            var keys = 0
            for master in try await masters() { keys += Int(try await master.call(["DBSIZE"]).integer ?? 0) }
            let memory = Self.field("used_memory_human", in: try await call(["INFO", "memory"]).string ?? "") ?? ""
            return Info(keys: keys, memory: memory)
        }
        let replies = try await pipeline([["DBSIZE"], ["INFO", "memory"]])
        return Info(keys: Int(try Self.checked(replies[0]).integer ?? 0),
                    memory: Self.field("used_memory_human", in: try Self.checked(replies[1]).string ?? "") ?? "")
    }

    /// In a cluster the cursor is "master:cursor": each master's keys are scanned to the end, then the next one's.
    public func scan(pattern: String, cursor: String = "0", count: Int = 200) async throws -> Scan {
        if isCluster {
            let masters = try await masters()
            guard !masters.isEmpty else { return Scan(cursor: "0", keys: []) }
            let parts = cursor.split(separator: ":", maxSplits: 1).map(String.init)
            let index = parts.count == 2 ? min(Int(parts[0]) ?? 0, masters.count - 1) : 0
            let page = try await masters[index].nodeScan(pattern: pattern, cursor: parts.count == 2 ? parts[1] : "0", count: count)
            let next = page.cursor != "0" ? "\(index):\(page.cursor)" : index + 1 < masters.count ? "\(index + 1):0" : "0"
            return Scan(cursor: next, keys: page.keys)
        }
        return try await nodeScan(pattern: pattern, cursor: cursor, count: count)
    }

    /// One node's own keys.
    func nodeScan(pattern: String, cursor: String, count: Int) async throws -> Scan {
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

    /// Commands written together and their replies read in order, error replies among them. In a cluster a reply that
    /// sends a command elsewhere — MOVED to the slot's master, ASK while the slot moves — is replaced by that node's.
    public func pipeline(_ commands: [[String]]) async throws -> [RedisReply] {
        var replies = try await written(commands)
        guard isCluster else { return replies }
        for (index, reply) in replies.enumerated() {
            guard case .error(let message) = reply, let (asking, address) = Self.redirect(message) else { continue }
            replies[index] = try await redirected(commands[index], to: address, asking: asking, hops: 1)
        }
        return replies
    }

    private func redirected(_ command: [String], to address: String, asking: Bool, hops: Int) async throws -> RedisReply {
        let node = try await node(address)
        let replies = try await node.written(asking ? [["ASKING"], command] : [command])
        let reply = replies[replies.count - 1]
        if hops < 5, case .error(let message) = reply, let (asking, next) = Self.redirect(message) {
            return try await redirected(command, to: next, asking: asking, hops: hops + 1)
        }
        return reply
    }

    /// "MOVED 3999 127.0.0.1:6381", "ASK 3999 host:port": whether it is ASK, and where.
    static func redirect(_ message: String) -> (asking: Bool, address: String)? {
        let parts = message.split(separator: " ")
        guard parts.count == 3, parts[0] == "MOVED" || parts[0] == "ASK" else { return nil }
        return (parts[0] == "ASK", String(parts[2]))
    }

    /// A connection to another node of the cluster, signed in as this one is; kept for the next command there.
    private func node(_ address: String) async throws -> RedisSession {
        if let node = nodes[address] { return node }
        guard var connection, let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]) else {
            throw RedisError(message: "The cluster sent a command to \(address), which can't be reached from here.")
        }
        var host = String(address[..<colon])
        // A node that doesn't know its own address says ":port"; it is where this one is.
        if host.isEmpty { host = connection.host }
        connection.host = host
        connection.port = port
        let node = RedisSession()
        try await node.connect(connection, cluster: false)
        nodes[address] = node
        return node
    }

    /// Every node of the cluster that isn't failing, masters and replicas; this node among them as itself.
    func clusterNodes() async throws -> [RedisSession] {
        let text = try await call(["CLUSTER", "NODES"]).string ?? ""
        var found: [RedisSession] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 8, !parts[2].contains("fail"), !parts[2].contains("noaddr") else { continue }
            let address = parts[1].split(separator: "@").first.map(String.init) ?? parts[1]
            found.append(parts[2].contains("myself") ? self : try await node(address))
        }
        return found
    }

    /// The cluster's masters that hold slots and aren't failing, in slot order; this node among them as itself.
    private func masters() async throws -> [RedisSession] {
        let text = try await call(["CLUSTER", "NODES"]).string ?? ""
        var found: [(slot: Int, session: RedisSession)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 9, parts[2].contains("master"), !parts[2].contains("fail") else { continue }
            let address = parts[1].split(separator: "@").first.map(String.init) ?? parts[1]
            let first = Int(parts[8].split(separator: "-").first ?? "") ?? 0
            found.append((first, parts[2].contains("myself") ? self : try await node(address)))
        }
        return found.sorted { $0.slot < $1.slot }.map(\.session)
    }

    private func written(_ commands: [[String]]) async throws -> [RedisReply] {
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
        let words = line.split(whereSeparator: \.isWhitespace).prefix(2).map { $0.lowercased() }
        guard let word = words.first else { return false }
        if word == "cluster" || word == "sentinel" {
            return words.count == 2 && readingSubcommands.contains(word + " " + words[1])
        }
        return reading.contains(word)
    }

    private static let readingSubcommands: Set<String> = [
        "cluster info", "cluster nodes", "cluster slots", "cluster shards", "cluster keyslot", "cluster countkeysinslot",
        "cluster myid", "cluster links", "sentinel masters", "sentinel master", "sentinel replicas", "sentinel slaves",
        "sentinel sentinels", "sentinel get-master-addr-by-name", "sentinel ckquorum", "sentinel info-cache", "sentinel myid"
    ]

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
