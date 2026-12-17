import Databases
import Foundation
import MCP

/// AI Studio's own SQL MCP server's tools — PostgreSQL, MySQL and MariaDB, SQL Server — over the native drivers of the
/// Databases page: the tables, a table's columns and indexes, read-only queries, the server's status, slow statements
/// and errors of a period, and statements that change things only when the server is allowed writes.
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
            Tool(name: "sql_compare_table", description: "Compare columns and indexes of the same table in two schemas. Return a read-only migration checklist with validation and destructive steps. Does not execute DDL.",
                 inputSchema: KafkaTools.schema(["schema": TrackerREST.string("Current schema"), "target_schema": TrackerREST.string("Proposed schema"),
                                                 "table": TrackerREST.string("Table name")], required: ["schema", "target_schema", "table"]),
                 annotations: TrackerREST.read),
            Tool(
                name: "sql_query",
                description: """
                Runs SQL in \(engine)'s dialect and returns the rows of its last result set, values as the database writes \
                them. It runs read-only: \(Self.readOnlyHow(connection.engine)). Use it for SELECT, EXPLAIN and the like. \
                For a period, filter on a time column: \(Self.periodExample(connection.engine)).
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
            Tool(
                name: "sql_status",
                description: """
                How \(engine) is now: version, uptime, the database's size, connections by state against the maximum, statements \
                running longer than min_seconds, blocked sessions and who blocks them, replication and its lag, cache hits, \
                deadlocks and rollbacks since start\(Self.statusExtra(connection.engine)). What the user may not read is named in notes.
                """,
                inputSchema: KafkaTools.schema([
                    "min_seconds": .object(["type": "number", "description": "Running statements this long or longer; 5 by default."]),
                ]),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "sql_slow_queries",
                description: """
                The slowest statements of a period, grouped by statement with calls, total, mean and longest time, and rows: \
                \(Self.slowSources(connection.engine)). Statements running now longer than min_ms come too.
                """,
                inputSchema: KafkaTools.schema(ToolPeriod.schema().merging([
                    "min_ms": .object(["type": "number", "description": "Only statements that took this long at least once; 500 by default."]),
                    "limit": .object(["type": "integer", "description": "Statements, up to 100; 20 by default."]),
                    "order": .object(["type": "string", "enum": ["total", "mean", "max", "calls"], "description": "By total time (default), mean, longest or calls."]),
                ]) { $1 }),
                annotations: .init(readOnlyHint: true, openWorldHint: true)
            ),
            Tool(
                name: "sql_errors",
                description: """
                The errors of a period, grouped with counts and first and last time: \(Self.errorSources(connection.engine)).
                """,
                inputSchema: KafkaTools.schema(ToolPeriod.schema().merging([
                    "limit": .object(["type": "integer", "description": "Kinds of errors per source, up to 100; 20 by default."]),
                    "warnings": .object(["type": "boolean", "description": "Warnings from the server's log as well, where it is read."]),
                ]) { $1 }),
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

    static func periodExample(_ engine: SQLConnection.Engine) -> String {
        switch engine {
        case .postgres: "WHERE created_at >= now() - interval '1 hour', or >= '2026-12-17 09:00+03' AND < '2026-12-17 10:00+03'"
        case .mysql: "WHERE created_at >= NOW() - INTERVAL 1 HOUR, or BETWEEN '2026-12-17 09:00:00' AND '2026-12-17 10:00:00' (the session's time zone)"
        case .mssql: "WHERE created_at >= DATEADD(hour, -1, SYSDATETIME()), or >= '2026-12-17T09:00:00' AND < '2026-12-17T10:00:00'"
        case .clickhouse: "WHERE event_time >= now() - INTERVAL 1 HOUR, or BETWEEN '2026-12-17 09:00:00' AND '2026-12-17 10:00:00'; a table's date column first, when it is sorted by it"
        case .redis: ""
        }
    }

    static func statusExtra(_ engine: SQLConnection.Engine) -> String {
        switch engine {
        case .postgres: ", replication slots and transaction ID age"
        case .mysql: ", InnoDB lock waits and Galera's state where it is one"
        case .mssql: ", the top waits, page life expectancy and availability groups' queues"
        case .clickhouse: ", memory, merges and replicated tables that lag"
        case .redis: ""
        }
    }

    static func slowSources(_ engine: SQLConnection.Engine) -> String {
        switch engine {
        case .postgres: "pg_stat_statements' totals since its reset (it keeps no per-period times), and the period's own from the server log when log_min_duration_statement is set and the log may be read"
        case .mysql: "performance_schema's statement digests last run in the period (totals since first seen), and the period's own from mysql.slow_log or the statement history"
        case .mssql: "the plan cache's statements last run in the period (totals since cached), and the period's own from Query Store where it is on"
        case .clickhouse: "system.query_log's finished queries of the period, with the 95th percentile"
        case .redis: ""
        }
    }

    static func errorSources(_ engine: SQLConnection.Engine) -> String {
        switch engine {
        case .postgres: "the server log's ERROR, FATAL and PANIC entries where the log may be read, and each database's deadlocks, conflicts, rollbacks and temp files since reset"
        case .mysql: "the error log (performance_schema.error_log, MySQL 8.0.22+), errors by number last raised in the period, failed statements and connection errors"
        case .mssql: "the exceptions ring buffer and the system_health session's errors and deadlocks, and error counters since start"
        case .clickhouse: "system.query_log's failed queries by exception code, system.errors last seen in the period, and replication queue failures"
        case .redis: ""
        }
    }

    public func call(_ name: String, _ arguments: [String: Value]) async -> CallTool.Result {
        do {
            let answer = try await answer(name, arguments)
            return CallTool.Result(content: [.text(text: try ToolOutput.text(answer), annotations: nil, _meta: nil)])
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func connected() async throws -> SQLSession {
        if let session, await session.isConnected { return session }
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
        case "sql_compare_table":
            let from = try text("schema"), to = try text("target_schema"), table = try text("table")
            let current = try await session.columns(from, table)
            let proposed = try await session.columns(to, table)
            guard !current.isEmpty, !proposed.isEmpty else { throw KafkaTools.Problem("Both tables must exist and be readable.") }
            let oldIndexes = try await session.indexes(from, table)
            let newIndexes = try await session.indexes(to, table)
            return Self.migrationPlan(current, proposed, oldIndexes: oldIndexes, newIndexes: newIndexes)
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
            let sql = try text("sql")
            return Self.rows(try await session.readOnly(sql, maxRows: maxRows))
        case "sql_explain":
            // EXPLAIN ANALYZE runs the statement, and a second statement after it would run too.
            let sql = try text("sql")
            return Self.rows(try await session.readOnly(sql, plan: true))
        case "sql_status":
            return await health(session).status(minSeconds: max(0, HealthShape.double(arguments["min_seconds"]) ?? 5))
        case "sql_slow_queries":
            let period = try ToolPeriod.parse(arguments)
            return await health(session).slowQueries(period, try HealthShape.options(arguments, minMS: 500))
        case "sql_errors":
            let period = try ToolPeriod.parse(arguments)
            let limit = min(100, max(1, Int(HealthShape.double(arguments["limit"]) ?? 20)))
            return await health(session).errors(period, limit: limit, warnings: arguments["warnings"]?.boolValue ?? false)
        case "sql_execute" where allowsWrites:
            return Self.rows(try await session.query(try text("sql"), maxRows: maxRows))
        default:
            throw KafkaTools.Problem("There's no tool \(name).")
        }
    }

    /// The server's views of itself, read the way sql_query reads.
    private func health(_ session: SQLSession) -> SQLHealth {
        SQLHealth(engine: connection.engine) { sql in Self.named(try await session.readOnly(sql, maxRows: 2000)) }
    }

    /// A result's rows by lowercased column name; NULLs left out.
    static func named(_ result: SQLResult) -> [HealthShape.Row] {
        let names = result.columns.map { $0.name.lowercased() }
        return result.rows.map { row in
            var named: HealthShape.Row = [:]
            for (index, cell) in row.enumerated() where index < names.count { if let cell { named[names[index]] = cell } }
            return named
        }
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

extension SQLTools {
    nonisolated static func compareColumns(_ old: [SQLSession.ColumnInfo], _ new: [SQLSession.ColumnInfo]) -> [String: Any] {
        let before = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(new.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let changed: [[String: Any]] = new.compactMap { column in
            guard let prior = before[column.name], prior != column else { return nil }
            return ["column": column.name, "from": prior.type, "to": column.type,
                    "nullable": [prior.nullable, column.nullable], "primary_key": [prior.primaryKey, column.primaryKey],
                    "default_changed": prior.default != column.default]
        }
        let required = new.filter { !$0.nullable && (before[$0.name]?.nullable ?? ($0.default == nil)) }
        return ["added": new.filter { before[$0.name] == nil }.map(\.name),
                "dropped": old.filter { after[$0.name] == nil }.map(\.name),
                "changed": changed, "check_backfill": required.map(\.name)]
    }
}

extension SQLTools {
    /// A review checklist, not executable SQL. Runtime index counters differ even for identical definitions.
    nonisolated static func migrationPlan(_ old: [SQLSession.ColumnInfo], _ new: [SQLSession.ColumnInfo],
                                         oldIndexes: [SQLSession.IndexInfo], newIndexes: [SQLSession.IndexInfo]) -> [String: Any] {
        var report = compareColumns(old, new)
        let columns = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let indexes = Dictionary(oldIndexes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let targets = Set(newIndexes.map(\.name))
        let removed = oldIndexes.filter { !targets.contains($0.name) }.map(\.name)
        let added = newIndexes.filter { indexes[$0.name] == nil }.map(\.name)
        let rebuilt = newIndexes.filter { index in
            guard let prior = indexes[index.name] else { return false }
            return prior.columns != index.columns || prior.unique != index.unique ||
                prior.primary != index.primary || prior.kind != index.kind || prior.partial != index.partial
        }.map(\.name)
        report["indexes"] = ["added": added, "review_rebuild": rebuilt, "dropped": removed]
        var steps: [[String: Any]] = []
        func step(_ action: String, _ names: [String], _ risk: String = "review") {
            if !names.isEmpty { steps.append(["action": action, "objects": names, "risk": risk]) }
        }
        let dropped = report["dropped"] as? [String] ?? []
        let required = report["check_backfill"] as? [String] ?? []
        let converted = new.filter { column in columns[column.name].map { $0.type != column.type } ?? false }.map(\.name)
        step("check_renames_dependencies_and_backup", dropped, "data_loss")
        step("validate_type_conversions", converted, "data_loss")
        step("add_columns_before_enforcing_constraints", report["added"] as? [String] ?? [])
        step("backfill_and_check_nulls", required)
        step("review_type_default_nullability_and_key_changes", new.filter { column in
            columns[column.name].map { $0 != column } ?? false
        }.map(\.name))
        let affected = Set(added + rebuilt)
        step("check_duplicates_before_unique_indexes", newIndexes.filter {
            affected.contains($0.name) && ($0.unique || $0.primary)
        }.map(\.name))
        step("create_indexes", added)
        step("review_index_rebuilds", rebuilt, "locking")
        step("verify_dependencies_before_removing_indexes", removed, "destructive")
        step("remove_columns_after_consumer_migration", dropped, "data_loss")
        report["migration_checklist"] = steps
        report["scope"] = "Columns and reported index definitions only. Verify foreign keys, triggers, data and rollback separately."
        return report
    }
}
