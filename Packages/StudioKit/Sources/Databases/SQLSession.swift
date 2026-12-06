import Foundation

/// Where a SQL database or Redis is, as the project's MCP server for it has it.
public struct SQLConnection: Sendable, Hashable {
    public enum Engine: String, Sendable, Hashable, CaseIterable {
        case postgres, mysql, mssql, clickhouse, redis

        public var title: String {
            switch self {
            case .postgres: "PostgreSQL"
            case .mysql: "MySQL"
            case .mssql: "SQL Server"
            case .clickhouse: "ClickHouse"
            case .redis: "Redis"
            }
        }
    }

    public var engine: Engine
    public var host: String
    public var port: Int?
    public var database: String
    public var user: String
    public var password: String
    /// TLS: on, off, or the driver's default when nil.
    public var ssl: Bool?

    public init(engine: Engine, host: String, port: Int? = nil, database: String = "", user: String = "", password: String = "", ssl: Bool? = nil) {
        self.engine = engine
        self.host = host
        self.port = port
        self.database = database
        self.user = user
        self.password = password
        self.ssl = ssl
    }

    var params: [String: HelperValue] {
        var params: [String: HelperValue] = ["engine": .string(engine.rawValue), "host": .string(host), "database": .string(database),
                                             "user": .string(user), "password": .string(password)]
        if let port { params["port"] = .number(Double(port)) }
        if let ssl { params["ssl"] = .bool(ssl) }
        return params
    }
}

/// A statement's answer: rows as text, nil being SQL's NULL; or how many rows it changed.
public struct SQLResult: Decodable, Sendable {
    public struct Column: Decodable, Sendable, Hashable {
        public let name: String
        public let type: String
    }

    public let columns: [Column]
    public let rows: [[String?]]
    public let affected: Int?
    /// More rows came than were asked for; the rest were left unread.
    public let truncated: Bool
    public let elapsedMS: Int
    /// The table's rows matching the filter, for a page of them; nil when counting failed.
    public let total: Int?
}

/// One SQL database through the helper — PostgreSQL, MySQL, SQL Server or ClickHouse with their own drivers.
public actor SQLSession {
    public struct Schema: Decodable, Sendable, Hashable, Identifiable {
        public struct Object: Decodable, Sendable, Hashable {
            public enum Kind: String, Decodable, Sendable { case table, view }
            public let name: String
            public let kind: Kind
        }

        public let schema: String
        public let objects: [Object]
        public var id: String { schema }
    }

    public struct ColumnInfo: Decodable, Sendable, Hashable, Identifiable {
        public let name: String
        public let type: String
        public let nullable: Bool
        public let `default`: String?
        public let primaryKey: Bool
        public var id: String { name }
    }

    public struct IndexInfo: Decodable, Sendable, Hashable, Identifiable {
        public let name: String
        public let columns: String
        public let unique: Bool
        public let primary: Bool
        public var id: String { name }
    }

    /// A table's rows a page at a time, with a WHERE and an ORDER BY as the user writes them.
    public struct Page: Sendable, Equatable {
        public var filter = ""
        public var orderBy = ""
        public var offset = 0
        public var limit = 100
        public init() {}
    }

    private let helper: NodeHelper
    public private(set) var version: String?

    public init(helper script: URL) throws {
        helper = try NodeHelper(script: script)
    }

    @discardableResult
    public func connect(_ connection: SQLConnection) async throws -> String {
        struct Answer: Decodable { let version: String }
        let answer: Answer = try await helper.call("connect", connection.params)
        version = answer.version
        return answer.version
    }

    public func close() async { await helper.stop() }

    public func tree() async throws -> [Schema] {
        try await helper.call("tree")
    }

    public func columns(_ schema: String, _ table: String) async throws -> [ColumnInfo] {
        try await helper.call("columns", ["schema": .string(schema), "table": .string(table)])
    }

    public func indexes(_ schema: String, _ table: String) async throws -> [IndexInfo] {
        try await helper.call("indexes", ["schema": .string(schema), "table": .string(table)])
    }

    /// Runs `sql`, reading at most `maxRows` rows. Cancelling the task stops the statement on the server.
    public func query(_ sql: String, maxRows: Int = 1000) async throws -> SQLResult {
        try await helper.call("query", ["sql": .string(sql), "maxRows": .number(Double(maxRows))])
    }

    public func rows(_ schema: String, _ table: String, _ page: Page) async throws -> SQLResult {
        try await helper.call("rows", ["schema": .string(schema), "table": .string(table), "where": .string(page.filter),
                                       "orderBy": .string(page.orderBy), "offset": .number(Double(page.offset)),
                                       "limit": .number(Double(page.limit))])
    }

    /// The database's plan for `sql`, without running it where the database allows.
    public func explain(_ sql: String) async throws -> SQLResult {
        try await helper.call("explain", ["sql": .string(sql)])
    }
}

/// One Redis database through the same helper.
public actor RedisSession {
    public struct Info: Decodable, Sendable {
        public let keys: Int
        public let memory: String
    }

    public struct Key: Decodable, Sendable, Hashable, Identifiable {
        public let key: String
        public let type: String
        /// Milliseconds left; negative without an expiry.
        public let ttl: Int
        public var id: String { key }
    }

    public struct Scan: Decodable, Sendable {
        /// "0" when the whole keyspace has been walked.
        public let cursor: String
        public let keys: [Key]
    }

    public struct Value: Decodable, Sendable {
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

    private let helper: NodeHelper
    public private(set) var version: String?

    public init(helper script: URL) throws {
        helper = try NodeHelper(script: script)
    }

    @discardableResult
    public func connect(_ connection: SQLConnection) async throws -> String {
        struct Answer: Decodable { let version: String }
        let answer: Answer = try await helper.call("connect", connection.params)
        version = answer.version
        return answer.version
    }

    public func close() async { await helper.stop() }

    public func info() async throws -> Info {
        try await helper.call("redisInfo")
    }

    public func scan(pattern: String, cursor: String = "0", count: Int = 200) async throws -> Scan {
        try await helper.call("scan", ["pattern": .string(pattern), "cursor": .string(cursor), "count": .number(Double(count))])
    }

    public func value(of key: String, limit: Int = 200) async throws -> Value {
        try await helper.call("value", ["key": .string(key), "limit": .number(Double(limit))])
    }

    /// A line as typed in redis-cli; its reply as redis-cli prints it.
    public func command(_ line: String) async throws -> String {
        try await helper.call("command", ["line": .string(line)])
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
}

extension SQLConnection {
    /// The connection an MCP server's environment describes — MCP Toolbox's PostgreSQL, MySQL and SQL Server, ClickHouse's
    /// and Redis's official servers — and whether the server was kept from writing. Nil for any other server.
    public static func from(environment env: [String: String]) -> (connection: SQLConnection, readOnly: Bool)? {
        func value(_ name: String) -> String { env[name]?.trimmingCharacters(in: .whitespaces) ?? "" }
        func on(_ name: String) -> Bool { value(name).lowercased() == "true" }
        for (prefix, engine) in [("POSTGRES", Engine.postgres), ("MYSQL", .mysql), ("MSSQL", .mssql)] where !value("\(prefix)_HOST").isEmpty {
            return (SQLConnection(engine: engine, host: value("\(prefix)_HOST"), port: Int(value("\(prefix)_PORT")), database: value("\(prefix)_DATABASE"),
                                  user: value("\(prefix)_USER"), password: value("\(prefix)_PASSWORD")), false)
        }
        if !value("CLICKHOUSE_HOST").isEmpty {
            return (SQLConnection(engine: .clickhouse, host: value("CLICKHOUSE_HOST"), port: Int(value("CLICKHOUSE_PORT")), database: value("CLICKHOUSE_DATABASE"),
                                  user: value("CLICKHOUSE_USER"), password: value("CLICKHOUSE_PASSWORD"), ssl: on("CLICKHOUSE_SECURE")),
                    !on("CLICKHOUSE_ALLOW_WRITE_ACCESS"))
        }
        if !value("REDIS_HOST").isEmpty {
            return (SQLConnection(engine: .redis, host: value("REDIS_HOST"), port: Int(value("REDIS_PORT")), database: value("REDIS_DB"),
                                  user: value("REDIS_USERNAME"), password: value("REDIS_PWD"), ssl: on("REDIS_SSL")), false)
        }
        return nil
    }
}
