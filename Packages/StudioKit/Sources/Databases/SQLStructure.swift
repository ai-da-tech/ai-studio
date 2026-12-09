import Foundation

/// A table's structure as its Structure page shows it: the columns, the indexes with their kind, size and use, and
/// the table's rows and bytes — each engine's own system views read for what they know. What a user may not read
/// (MySQL's performance schema, SQL Server's server state) is left out, with the reason.
public struct SQLTableStructure: Sendable {
    public var columns: [SQLSession.ColumnInfo]
    public var indexes: [SQLSession.IndexInfo]
    /// Rows as the server estimates them.
    public var rows: Int?
    public var dataBytes: Int?
    public var indexBytes: Int?
    /// Since when index use is counted: the statistics' reset or the server's start.
    public var usageSince: Date?
    /// Why sizes or use couldn't be read, when they couldn't.
    public var statsError: String?
}

extension SQLSession {
    public func structure(_ schema: String, _ table: String) async throws -> SQLTableStructure {
        async let columns = columns(schema, table)
        async let indexes = indexes(schema, table)
        var structure = SQLTableStructure(columns: try await columns, indexes: try await indexes)
        guard let engine else { return structure }
        var problems: [String] = []
        func note(_ read: (rows: SQLRows?, problem: String?)) -> SQLRows? {
            if let problem = read.problem { problems.append(problem) }
            return read.rows
        }
        var details: [String: [String: String]] = [:]
        var stats: [String: String] = [:]
        switch engine {
        case .postgres:
            let s = Self.postgresLiteral(schema), t = Self.postgresLiteral(table)
            for row in note(await rowsOrProblem("""
                SELECT i.relname AS name, am.amname AS kind, pg_relation_size(ix.indexrelid) AS size, s.idx_scan AS scans,
                       ix.indisvalid AS valid, pg_get_expr(ix.indpred, ix.indrelid) AS partial
                FROM pg_index ix JOIN pg_class t ON t.oid = ix.indrelid JOIN pg_class i ON i.oid = ix.indexrelid
                JOIN pg_namespace n ON n.oid = t.relnamespace JOIN pg_am am ON am.oid = i.relam
                LEFT JOIN pg_stat_all_indexes s ON s.indexrelid = ix.indexrelid
                WHERE n.nspname = \(s) AND t.relname = \(t)
                """))?.rows ?? [] { if let name = row["name"] { details[name] = row } }
            stats = note(await rowsOrProblem("""
                SELECT CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS rows,
                       pg_table_size(c.oid) AS data, pg_indexes_size(c.oid) AS indexes,
                       EXTRACT(EPOCH FROM COALESCE((SELECT stats_reset FROM pg_stat_database WHERE datname = current_database()),
                                                   pg_postmaster_start_time()))::bigint AS since
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = \(s) AND c.relname = \(t)
                """))?.first ?? [:]
        case .mysql:
            let s = MySQLDriver.literal(schema), t = MySQLDriver.literal(table)
            for row in note(await rowsOrProblem("""
                SELECT index_name AS name, MAX(index_type) AS kind FROM information_schema.statistics
                WHERE table_schema = \(s) AND table_name = \(t) GROUP BY index_name
                """))?.rows ?? [] { if let name = row["name"] { details[name, default: [:]].merge(row) { $1 } } }
            for row in note(await rowsOrProblem("""
                SELECT index_name AS name, stat_value * @@innodb_page_size AS size FROM mysql.innodb_index_stats
                WHERE database_name = \(s) AND table_name = \(t) AND stat_name = 'size'
                """))?.rows ?? [] { if let name = row["name"] { details[name, default: [:]].merge(row) { $1 } } }
            for row in note(await rowsOrProblem("""
                SELECT index_name AS name, count_fetch AS scans FROM performance_schema.table_io_waits_summary_by_index_usage
                WHERE object_schema = \(s) AND object_name = \(t) AND index_name IS NOT NULL
                """))?.rows ?? [] { if let name = row["name"] { details[name, default: [:]].merge(row) { $1 } } }
            stats = note(await rowsOrProblem("""
                SELECT table_rows AS `rows`, data_length AS data, index_length AS indexes,
                       UNIX_TIMESTAMP() - (SELECT variable_value FROM performance_schema.global_status WHERE variable_name = 'Uptime') AS since
                FROM information_schema.tables WHERE table_schema = \(s) AND table_name = \(t)
                """))?.first ?? [:]
        case .mssql:
            let object = "OBJECT_ID(QUOTENAME(\(SQLServerDriver.literal(schema))) + N'.' + QUOTENAME(\(SQLServerDriver.literal(table))))"
            for row in note(await rowsOrProblem("""
                SELECT i.name AS name, i.type_desc AS kind, SUM(ps.used_page_count) * 8192 AS size,
                       MAX(ISNULL(us.user_seeks, 0) + ISNULL(us.user_scans, 0) + ISNULL(us.user_lookups, 0)) AS scans,
                       CASE WHEN MAX(CAST(i.is_disabled AS int)) = 1 THEN 'false' ELSE 'true' END AS valid, MAX(i.filter_definition) AS partial
                FROM sys.indexes i
                LEFT JOIN sys.dm_db_partition_stats ps ON ps.object_id = i.object_id AND ps.index_id = i.index_id
                LEFT JOIN sys.dm_db_index_usage_stats us ON us.object_id = i.object_id AND us.index_id = i.index_id AND us.database_id = DB_ID()
                WHERE i.object_id = \(object) AND i.name IS NOT NULL GROUP BY i.name, i.type_desc
                """))?.rows ?? [] { if let name = row["name"] { details[name] = row } }
            stats = note(await rowsOrProblem("""
                SELECT SUM(CASE WHEN index_id IN (0, 1) THEN row_count END) AS rows,
                       SUM(CASE WHEN index_id IN (0, 1) THEN used_page_count END) * 8192 AS data,
                       SUM(CASE WHEN index_id > 1 THEN used_page_count END) * 8192 AS indexes
                FROM sys.dm_db_partition_stats WHERE object_id = \(object)
                """))?.first ?? [:]
            if let since = note(await rowsOrProblem("SELECT DATEDIFF_BIG(SECOND, '1970-01-01', sqlserver_start_time) AS since FROM sys.dm_os_sys_info"))?.first["since"] {
                stats["since"] = since
            }
        case .clickhouse:
            let s = Self.clickHouseLiteral(schema), t = Self.clickHouseLiteral(table)
            for row in note(await rowsOrProblem("""
                SELECT name, type AS kind, data_compressed_bytes AS size FROM system.data_skipping_indices
                WHERE database = \(s) AND table = \(t)
                """))?.rows ?? [] { if let name = row["name"] { details[name] = row } }
            if let primary = note(await rowsOrProblem("""
                SELECT sum(primary_key_size) AS size FROM system.parts WHERE active AND database = \(s) AND table = \(t)
                """))?.first["size"] {
                details["PRIMARY KEY"] = ["size": primary, "kind": "sparse"]
            }
            stats = note(await rowsOrProblem("SELECT total_rows AS rows, total_bytes AS data FROM system.tables WHERE database = \(s) AND name = \(t)"))?.first ?? [:]
        case .redis:
            break
        }
        structure.indexes = structure.indexes.map { index in
            guard let row = details[index.name] else { return index }
            var index = index
            index.kind = row["kind"].flatMap { $0.isEmpty ? nil : $0 }
            index.size = row.number("size").map { Int($0) }
            index.scans = row.number("scans").map { Int($0) }
            if let valid = row["valid"] { index.valid = valid == "true" || valid == "t" || valid == "1" }
            index.partial = row["partial"].flatMap { $0.isEmpty ? nil : $0 }
            return index
        }
        structure.rows = stats.number("rows").map { Int($0) }
        structure.dataBytes = stats.number("data").map { Int($0) }
        structure.indexBytes = stats.number("indexes").map { Int($0) }
            ?? (structure.indexes.contains { $0.size != nil } ? structure.indexes.compactMap(\.size).reduce(0, +) : nil)
        structure.usageSince = stats.number("since").map { Date(timeIntervalSince1970: $0) }
        structure.statsError = problems.first
        return structure
    }

    private func rowsOrProblem(_ sql: String) async -> (rows: SQLRows?, problem: String?) {
        do { return (SQLRows(try await query(sql, maxRows: 10_000)), nil) } catch { return (nil, error.localizedDescription) }
    }

    /// A string as PostgreSQL reads it with standard strings or without.
    static func postgresLiteral(_ text: String) -> String {
        let quoted = text.replacingOccurrences(of: "'", with: "''")
        return text.contains("\\") ? "E'" + quoted.replacingOccurrences(of: "\\", with: "\\\\") + "'" : "'" + quoted + "'"
    }

    static func clickHouseLiteral(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
