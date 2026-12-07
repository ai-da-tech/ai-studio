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
    /// TLS beyond the system's trust: the server's own authority, the client's certificate, or no check at all.
    public var tls = TLSFiles()

    /// Files for TLS, as paths: a PEM bundle of authorities (or a folder of them), the client's certificate and key
    /// (PEM, or a PKCS#12 certificate with the key inside), and whether the server's certificate is checked.
    public struct TLSFiles: Sendable, Hashable {
        public var authorities: String?
        public var certificate: String?
        public var key: String?
        public var verifies = true

        public init(authorities: String? = nil, certificate: String? = nil, key: String? = nil, verifies: Bool = true) {
            self.authorities = authorities
            self.certificate = certificate
            self.key = key
            self.verifies = verifies
        }
    }

    /// Who and where, for the sidebar: `user@host:port/database`; no password.
    public var place: String {
        var text = port.map { "\(host):\($0)" } ?? host
        if !user.isEmpty { text = "\(user)@\(text)" }
        if !database.isEmpty { text += "/\(database)" }
        return text
    }

    public init(engine: Engine, host: String, port: Int? = nil, database: String = "", user: String = "", password: String = "", ssl: Bool? = nil) {
        self.engine = engine
        self.host = host
        self.port = port
        self.database = database
        self.user = user
        self.password = password
        self.ssl = ssl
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
    /// More rows match than were counted: `total` is where counting stopped.
    public var totalIsCapped = false

    private enum CodingKeys: String, CodingKey { case columns, rows, affected, truncated, elapsedMS, total }

    init(columns: [Column], rows: [[String?]], affected: Int?, truncated: Bool, elapsedMS: Int, total: Int? = nil) {
        self.columns = columns
        self.rows = rows
        self.affected = affected
        self.truncated = truncated
        self.elapsedMS = elapsedMS
        self.total = total
    }
}

/// One SQL database — PostgreSQL, MySQL, SQL Server or ClickHouse — each over its own protocol.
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

    private var driver: (any SQLDriver)?
    public private(set) var version: String?

    public init() {}

    @discardableResult
    public func connect(_ connection: SQLConnection) async throws -> String {
        let driver: any SQLDriver
        switch connection.engine {
        case .clickhouse: driver = ClickHouseDriver()
        case .postgres: driver = PostgresDriver()
        case .mysql: driver = MySQLDriver()
        case .mssql: driver = SQLServerDriver()
        default:
            throw SQLFailure("\(connection.engine.title) opens in a session of its own.")
        }
        self.driver = driver
        do {
            let version = try await driver.connect(connection)
            self.version = version
            return version
        } catch {
            await driver.close()
            self.driver = nil
            throw error
        }
    }

    public func close() async {
        await driver?.close()
        driver = nil
    }

    private func connected() throws -> any SQLDriver {
        guard let driver else { throw SQLFailure("Not connected.") }
        return driver
    }

    public func tree() async throws -> [Schema] {
        try await connected().tree()
    }

    public func columns(_ schema: String, _ table: String) async throws -> [ColumnInfo] {
        try await connected().columns(schema, table)
    }

    public func indexes(_ schema: String, _ table: String) async throws -> [IndexInfo] {
        try await connected().indexes(schema, table)
    }

    /// Runs `sql`, reading at most `maxRows` rows. Cancelling the task stops the statement on the server.
    public func query(_ sql: String, maxRows: Int = 1000) async throws -> SQLResult {
        try await connected().query(sql, maxRows: maxRows)
    }

    /// ClickHouse refusing writes for this statement alone; other engines are kept read-only by their transactions.
    public func readOnlyClickHouseQuery(_ sql: String, maxRows: Int) async throws -> SQLResult {
        guard let driver = try connected() as? ClickHouseDriver else { throw SQLFailure("Not ClickHouse.") }
        return try await driver.query(sql, maxRows: maxRows, readOnly: true)
    }

    /// Rows are counted up to this many: counting all of a large table's takes longer than the page they're for.
    public static let countLimit = 10_000

    /// A page of a table's rows, with how many match the filter.
    public func rows(_ schema: String, _ table: String, _ page: Page) async throws -> SQLResult {
        let driver = try connected()
        let rows = try await driver.query(driver.page(schema, table, page), maxRows: page.limit)
        let counted = try? await driver.query(driver.count(schema, table, filter: page.filter), maxRows: 1)
        let total = counted?.rows.first?.first.flatMap { $0.flatMap { Int($0) } }
        var result = SQLResult(columns: rows.columns, rows: rows.rows, affected: rows.affected, truncated: rows.truncated,
                               elapsedMS: rows.elapsedMS, total: total.map { min($0, Self.countLimit) })
        result.totalIsCapped = (total ?? 0) > Self.countLimit
        return result
    }

    /// The database's plan for `sql`, without running it where the database allows.
    public func explain(_ sql: String) async throws -> SQLResult {
        try await connected().explain(sql)
    }
}

extension SQLConnection {
    /// The connection an MCP server's environment describes — AI Studio's own SQL server (as MCP Toolbox's PostgreSQL, MySQL and SQL Server were set), ClickHouse's
    /// and Redis's official servers — and whether the server was kept from writing. Nil for any other server.
    public static func from(environment env: [String: String]) -> (connection: SQLConnection, readOnly: Bool)? {
        func value(_ name: String) -> String { env[name]?.trimmingCharacters(in: .whitespaces) ?? "" }
        func on(_ name: String) -> Bool { value(name).lowercased() == "true" }
        for (prefix, engine) in [("POSTGRES", Engine.postgres), ("MYSQL", .mysql), ("MSSQL", .mssql)] where !value("\(prefix)_HOST").isEmpty {
            return (SQLConnection(engine: engine, host: value("\(prefix)_HOST"), port: Int(value("\(prefix)_PORT")), database: value("\(prefix)_DATABASE"),
                                  user: value("\(prefix)_USER"), password: value("\(prefix)_PASSWORD")), on("\(prefix)_READ_ONLY"))
        }
        if !value("CLICKHOUSE_HOST").isEmpty {
            return (SQLConnection(engine: .clickhouse, host: value("CLICKHOUSE_HOST"), port: Int(value("CLICKHOUSE_PORT")), database: value("CLICKHOUSE_DATABASE"),
                                  user: value("CLICKHOUSE_USER"), password: value("CLICKHOUSE_PASSWORD"), ssl: on("CLICKHOUSE_SECURE")),
                    !on("CLICKHOUSE_ALLOW_WRITE_ACCESS"))
        }
        if !value("REDIS_HOST").isEmpty {
            // TLS as redis/mcp-redis reads it: REDIS_SSL ("true", "1" or "t"), REDIS_SSL_CA_CERTS or REDIS_SSL_CA_PATH,
            // REDIS_SSL_CERTFILE with REDIS_SSL_KEYFILE, and REDIS_SSL_CERT_REQS ("required" by default, "none").
            var connection = SQLConnection(engine: .redis, host: value("REDIS_HOST"), port: Int(value("REDIS_PORT")), database: value("REDIS_DB"),
                                           user: value("REDIS_USERNAME"), password: value("REDIS_PWD"),
                                           ssl: ["true", "1", "t"].contains(value("REDIS_SSL").lowercased()))
            func path(_ name: String) -> String? { value(name).isEmpty ? nil : value(name) }
            connection.tls = TLSFiles(authorities: path("REDIS_SSL_CA_CERTS") ?? path("REDIS_SSL_CA_PATH"), certificate: path("REDIS_SSL_CERTFILE"),
                                      key: path("REDIS_SSL_KEYFILE"), verifies: value("REDIS_SSL_CERT_REQS").lowercased() != "none")
            return (connection, on("REDIS_READ_ONLY"))
        }
        return nil
    }
}
