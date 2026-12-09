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
        /// The engine's kind of index: btree, gin, BTREE, FULLTEXT, NONCLUSTERED, minmax…
        public var kind: String?
        /// Bytes on disk; nil when the server doesn't say or won't tell this user.
        public var size: Int?
        /// Times queries used it since `TableStructure.usageSince` (MySQL: rows read through it).
        public var scans: Int?
        /// False while it can't be used: PostgreSQL's invalid index, SQL Server's disabled one.
        public var valid: Bool?
        /// The WHERE of a partial (filtered) index.
        public var partial: String?
        public var id: String { name }

        public init(name: String, columns: String, unique: Bool, primary: Bool) {
            self.name = name
            self.columns = columns
            self.unique = unique
            self.primary = primary
        }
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
    private(set) var engine: SQLConnection.Engine?
    public private(set) var version: String?
    public var isConnected: Bool { driver != nil }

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
        engine = connection.engine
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

    /// `sql` — or its plan — kept from writing, as each engine allows: one statement, none that manages the
    /// transaction or the session (`SQLGuard`), in a read-only transaction (PostgreSQL, MySQL), with ClickHouse's
    /// readonly setting, or in a transaction that is rolled back (SQL Server). What was set for it is undone after;
    /// when that fails, the connection goes, so nothing of it is left for the next statement.
    public func readOnly(_ sql: String, maxRows: Int = 1000, plan: Bool = false) async throws -> SQLResult {
        let driver = try connected()
        guard let engine else { throw SQLFailure("Not connected.") }
        if let refusal = SQLGuard.refusal(sql, engine: engine) { throw SQLFailure(refusal) }
        let around: (before: String, after: String)? = switch engine {
        case .postgres: ("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY", "SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE")
        case .mysql: ("SET SESSION TRANSACTION READ ONLY", "SET SESSION TRANSACTION READ WRITE")
        case .mssql: ("BEGIN TRANSACTION", "IF @@TRANCOUNT > 0 ROLLBACK")
        default: nil
        }
        guard let around else {
            if plan { return try await driver.explain(sql) }
            guard let clickHouse = driver as? ClickHouseDriver else { throw SQLFailure("\(engine.title) has no read-only mode here.") }
            return try await clickHouse.query(sql, maxRows: maxRows, readOnly: true)
        }
        _ = try await driver.query(around.before, maxRows: 0)
        var result: Result<SQLResult, any Error>
        do {
            result = .success(plan ? try await driver.explain(sql) : try await driver.query(sql, maxRows: maxRows))
        } catch {
            result = .failure(error)
        }
        // SQL Server's only guard is the transaction: one the statement ended may have kept what it changed.
        if engine == .mssql, case .success = result,
           let open = try? await driver.query("SELECT @@TRANCOUNT", maxRows: 1), let cell = open.rows.first?.first ?? nil, Int(cell) == 0 {
            result = .failure(SQLFailure("The statement ended the read-only transaction, so what it changed may have been kept."))
        }
        // What SQL Server changed is undone with the transaction: say so rather than report rows changed.
        if engine == .mssql, case .success(let done) = result, !plan, done.columns.isEmpty, (done.affected ?? 0) > 0 {
            result = .failure(SQLFailure("Read-only: the statement would change \(done.affected ?? 0) rows, and was rolled back."))
        }
        do {
            _ = try await driver.query(around.after, maxRows: 0)
        } catch {
            await close()
        }
        return try result.get()
    }

    /// The plan of the statement that reads a page of a table's rows, as `rows` runs it, kept from writing.
    public func explainRows(_ schema: String, _ table: String, _ page: Page) async throws -> SQLResult {
        let driver = try connected()
        return try await readOnly(driver.page(schema, table, page), plan: true)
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
