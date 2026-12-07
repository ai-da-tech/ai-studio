import Databases
import Foundation
import MCP

/// AI Studio's own SQL MCP server's tools — PostgreSQL, MySQL and MariaDB, SQL Server — over the native drivers of the
/// Databases page: the tables, a table's columns and indexes, read-only queries, and statements that change things
/// only when the server is allowed writes.
public actor SQLTools {
    let connection: SQLConnection
    let allowsWrites: Bool
    private var session: SQLSession?

    public init(connection: SQLConnection, allowsWrites: Bool) {
        self.connection = connection
        self.allowsWrites = allowsWrites
    }

    nonisolated public var tools: [Tool] {
        let engine = connection.engine.title
        var tools = [
            Tool(
                name: "sql_list_tables", description: "The \(engine) database's schemas with their tables and views.",
                inputSchema: KafkaTools.schema(["schema": .object(["type": "string", "description": "Only this schema."])]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "sql_describe_table", description: "A table's columns (type, nullable, default, primary key) and its indexes.",
                inputSchema: KafkaTools.schema(["schema": .object(["type": "string"]), "table": .object(["type": "string"])], required: ["schema", "table"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "sql_query",
                description: """
                Runs SQL in \(engine)'s dialect and returns the rows of its last result set, values as the database writes \
                them. It runs read-only: \(Self.readOnlyHow(connection.engine)). Use it for SELECT, EXPLAIN and the like.
                """,
                inputSchema: KafkaTools.schema([
                    "sql": .object(["type": "string"]),
                    "max_rows": .object(["type": "integer", "description": "At most this many rows, up to 1000; 100 by default."]),
                ], required: ["sql"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "sql_explain", description: "The database's plan for a statement, without running it where \(engine) allows.",
                inputSchema: KafkaTools.schema(["sql": .object(["type": "string"])], required: ["sql"]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
        ]
        if allowsWrites {
            tools.append(Tool(
                name: "sql_execute",
                description: "Runs SQL that may change data or schema (INSERT, UPDATE, DELETE, DDL) and returns the rows affected, or the rows of a result set.",
                inputSchema: KafkaTools.schema([
                    "sql": .object(["type": "string"]),
                    "max_rows": .object(["type": "integer", "description": "At most this many rows back, up to 1000; 100 by default."]),
                ], required: ["sql"]),
                annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
            ))
        }
        return tools
    }

    static func readOnlyHow(_ engine: SQLConnection.Engine) -> String {
        switch engine {
        case .mssql: "inside a transaction that is always rolled back"
        case .clickhouse: "with ClickHouse's readonly setting, so writes and schema changes fail"
        default: "in a read-only transaction, so writes fail"
        }
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            let data = try JSONSerialization.data(withJSONObject: answer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return CallTool.Result(content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func connected() async throws -> SQLSession {
        if let session { return session }
        let session = SQLSession()
        try await session.connect(connection)
        self.session = session
        return session
    }

    private func answer(_ name: String, _ arguments: [String: Value]) async throws -> Any {
        func text(_ key: String) throws -> String {
            guard let value = arguments[key]?.stringValue, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw KafkaTools.Problem("Give \(key).")
            }
            return value
        }
        let maxRows = min(1000, max(1, arguments["max_rows"]?.intValue ?? arguments["max_rows"]?.doubleValue.map { Int($0) } ?? 100))
        let session = try await connected()
        switch name {
        case "sql_list_tables":
            let wanted = arguments["schema"]?.stringValue
            return try await session.tree().filter { wanted == nil || $0.schema == wanted }.map { schema in
                ["schema": schema.schema, "objects": schema.objects.map { ["name": $0.name, "kind": $0.kind == .view ? "view" : "table"] }] as [String: Any]
            }
        case "sql_describe_table":
            let schema = try text("schema"), table = try text("table")
            let columns = try await session.columns(schema, table)
            if columns.isEmpty { throw KafkaTools.Problem("There's no table \(schema).\(table).") }
            let indexes = try await session.indexes(schema, table)
            return [
                "columns": columns.map { ["name": $0.name, "type": $0.type, "nullable": $0.nullable, "default": $0.default ?? NSNull(), "primary_key": $0.primaryKey] as [String: Any] },
                "indexes": indexes.map { ["name": $0.name, "columns": $0.columns, "unique": $0.unique, "primary": $0.primary] as [String: Any] },
            ]
        case "sql_query":
            return Self.rows(try await readOnly(session, try text("sql"), maxRows: maxRows))
        case "sql_explain":
            return Self.rows(try await session.explain(try text("sql")))
        case "sql_execute" where allowsWrites:
            return Self.rows(try await session.query(try text("sql"), maxRows: maxRows))
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    /// The statement with writes kept out as each engine allows; what was set for it is undone before the next call.
    private func readOnly(_ session: SQLSession, _ sql: String, maxRows: Int) async throws -> SQLResult {
        let around: (before: String, after: String)? = switch connection.engine {
        case .postgres: ("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY", "SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE")
        case .mysql: ("SET SESSION TRANSACTION READ ONLY", "SET SESSION TRANSACTION READ WRITE")
        case .mssql: ("BEGIN TRANSACTION", "IF @@TRANCOUNT > 0 ROLLBACK")
        default: nil
        }
        guard let around else { return try await session.readOnlyClickHouseQuery(sql, maxRows: maxRows) }
        _ = try await session.query(around.before, maxRows: 0)
        let result: Result<SQLResult, any Error>
        do {
            result = .success(try await session.query(sql, maxRows: maxRows))
        } catch {
            result = .failure(error)
        }
        do {
            _ = try await Task.detached { try await session.query(around.after, maxRows: 0) }.value
        } catch {
            // Not undone: the connection goes, and the next call opens a clean one.
            await session.close()
            self.session = nil
        }
        return try result.get()
    }

    static func rows(_ result: SQLResult) -> [String: Any] {
        if result.columns.isEmpty { return ["rows_affected": result.affected ?? 0, "elapsed_ms": result.elapsedMS] }
        return [
            "columns": result.columns.map { ["name": $0.name, "type": $0.type] },
            "rows": result.rows.map { row in row.map { cell -> Any in cell ?? NSNull() } },
            "truncated": result.truncated,
            "elapsed_ms": result.elapsedMS,
        ]
    }

    public func close() async {
        await session?.close()
        session = nil
    }
}
