import Foundation

// The SQL databases' Overview pages: each engine's own views of itself — connections, load, memory, replication or
// cluster, what runs now and what is largest — read into the one DatabaseOverview every engine fills.

/// A result's rows by column name, for reading the server's views.
struct SQLRows {
    let rows: [[String: String]]

    init(_ result: SQLResult) {
        let names = result.columns.map { $0.name.lowercased() }
        rows = result.rows.map { row in
            var named: [String: String] = [:]
            for (index, cell) in row.enumerated() where index < names.count { if let cell { named[names[index]] = cell } }
            return named
        }
    }

    var first: [String: String] { rows.first ?? [:] }

    /// Two columns as a dictionary: SHOW STATUS's Variable_name and Value, system.metrics' metric and value.
    func pairs(_ key: String, _ value: String) -> [String: String] {
        var pairs: [String: String] = [:]
        for row in rows { if let name = row[key], let text = row[value] { pairs[name] = text } }
        return pairs
    }
}

extension Dictionary where Key == String, Value == String {
    func number(_ key: String) -> Double? { self[key].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
}

extension SQLSession {
    public func overview() async throws -> DatabaseOverview {
        guard let engine = engine else { throw SQLFailure("Not connected.") }
        switch engine {
        case .postgres: return await postgresOverview()
        case .mysql: return await mysqlOverview()
        case .mssql: return await sqlServerOverview()
        case .clickhouse: return await clickHouseOverview()
        case .redis: throw SQLFailure("Redis opens in a session of its own.")
        }
    }

    /// Stops a statement found by `overview`: its backend, thread, session or query id.
    public func cancelOperation(_ id: String) async throws {
        guard let engine = engine else { throw SQLFailure("Not connected.") }
        let digits = id.allSatisfy(\.isNumber)
        switch engine {
        case .postgres:
            guard digits else { throw SQLFailure("Not a backend's pid: \(id)") }
            _ = try await query("SELECT pg_cancel_backend(\(id))", maxRows: 1)
        case .mysql:
            guard digits else { throw SQLFailure("Not a thread's id: \(id)") }
            _ = try await query("KILL QUERY \(id)", maxRows: 0)
        case .mssql:
            guard digits else { throw SQLFailure("Not a session's id: \(id)") }
            _ = try await query("KILL \(id)", maxRows: 0)
        case .clickhouse:
            _ = try await query("KILL QUERY WHERE query_id = '\(id.replacingOccurrences(of: "'", with: "''"))' ASYNC", maxRows: 10)
        case .redis:
            break
        }
    }

    /// The rows of `sql` by column name; a failure goes into the notes and gives nothing.
    private func rows(_ sql: String, _ what: String, _ notes: inout [String], maxRows: Int = 500) async -> SQLRows? {
        do {
            return SQLRows(try await query(sql, maxRows: maxRows))
        } catch {
            notes.append("\(what): \(error.localizedDescription)")
            return nil
        }
    }

    private func title(_ name: String) -> String {
        guard let version, !version.isEmpty else { return name }
        let words = version.split(separator: " ").map(String.init).filter { $0 != "MySQL" || name == "MySQL" }
        let short = words.prefix(2).joined(separator: " ").replacingOccurrences(of: "-MariaDB", with: " ").split(separator: "-").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return short.lowercased().hasPrefix(name.lowercased()) ? short : "\(name) \(short)"
    }

    // MARK: PostgreSQL

    private func postgresOverview() async -> DatabaseOverview {
        typealias Metric = DatabaseOverview.Metric
        var overview = DatabaseOverview(title: title("PostgreSQL"))
        var notes: [String] = []
        let activity = await rows("""
            SELECT count(*) AS total, count(*) FILTER (WHERE state = 'active') AS active,
                   count(*) FILTER (WHERE wait_event_type = 'Lock') AS locked,
                   current_setting('max_connections') AS max,
                   extract(epoch FROM now() - pg_postmaster_start_time()) AS uptime,
                   pg_database_size(current_database()) AS size, current_setting('shared_buffers') AS buffers,
                   pg_is_in_recovery() AS recovery
            FROM pg_stat_activity WHERE backend_type = 'client backend'
            """, "pg_stat_activity", &notes)?.first ?? [:]
        if let total = activity.number("total") {
            let max = activity.number("max")
            overview.metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(total), detail: max.map { "of \(OverviewFormat.count($0))" },
                                           tone: (max.map { total / $0 } ?? 0) > 0.8 ? .warning : .normal, fill: max.map { total / $0 }, amount: total))
        }
        if let active = activity.number("active") { overview.metrics.append(Metric("conn.active", "Active", OverviewFormat.count(active), amount: active)) }
        if let locked = activity.number("locked") {
            overview.metrics.append(Metric("queue", "Waiting for locks", OverviewFormat.count(locked), tone: locked > 0 ? .warning : .normal, amount: locked))
        }
        let database = await rows("""
            SELECT sum(xact_commit) AS commits, sum(xact_rollback) AS rollbacks, sum(tup_returned) AS returned, sum(tup_fetched) AS fetched,
                   sum(tup_inserted) AS inserted, sum(tup_updated) AS updated, sum(tup_deleted) AS deleted,
                   sum(blks_hit) AS hit, sum(blks_read) AS read, sum(deadlocks) AS deadlocks, sum(temp_bytes) AS temp
            FROM pg_stat_database
            """, "pg_stat_database", &notes)?.first ?? [:]
        for (key, id, title) in [("commits", "op.commit", "Commits"), ("rollbacks", "op.rollback", "Rollbacks")] {
            if let value = database.number(key) { overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start", counter: value)) }
        }
        for (key, id, title) in [("fetched", "rows.fetched", "Rows read"), ("inserted", "rows.inserted", "Rows inserted"),
                                 ("updated", "rows.updated", "Rows updated"), ("deleted", "rows.deleted", "Rows deleted")] {
            if let value = database.number(key) { overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start", counter: value)) }
        }
        if let hit = database.number("hit"), let read = database.number("read"), hit + read > 0 {
            let ratio = hit / (hit + read)
            overview.metrics.append(Metric("cachehit", "Cache hits", OverviewFormat.percent(ratio), detail: "blocks found in shared buffers",
                                           tone: ratio < 0.9 ? .warning : .normal, fill: ratio))
        }
        if let deadlocks = database.number("deadlocks") {
            overview.metrics.append(Metric("deadlocks", "Deadlocks", OverviewFormat.count(deadlocks), detail: "since start", tone: deadlocks > 0 ? .warning : .normal))
        }
        if let size = activity.number("size") {
            overview.metrics.append(Metric("size", "Database size", OverviewFormat.bytes(size), detail: activity["buffers"].map { "shared buffers \($0)" }))
        }
        if let uptime = activity.number("uptime") { overview.metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime))) }

        // Replication: a primary's standbys, or the primary a standby follows.
        if activity["recovery"] == "t" || activity["recovery"] == "true" {
            let receiver = await rows("""
                SELECT sender_host, sender_port, status, extract(epoch FROM now() - pg_last_xact_replay_timestamp()) AS lag
                FROM pg_stat_wal_receiver
                """, "pg_stat_wal_receiver", &notes)?.first ?? [:]
            let lag = receiver.number("lag")
            overview.nodes = [DatabaseOverview.Node(id: "primary", name: [receiver["sender_host"], receiver["sender_port"]].compactMap { $0 }.joined(separator: ":"),
                                                    role: "primary", health: receiver["status"] == "streaming" ? .good : .warning, details: [receiver["status"] ?? ""],
                                                    children: [DatabaseOverview.Node(id: "self", name: String(localized: "this server"), role: "standby",
                                                                                     health: (lag ?? 0) > 60 ? .warning : .good,
                                                                                     details: lag.map { ["replay lag \(OverviewFormat.duration($0))"] } ?? [])])]
        } else if let standbys = await rows("""
            SELECT application_name, client_addr, state, sync_state, extract(epoch FROM replay_lag) AS lag
            FROM pg_stat_replication
            """, "pg_stat_replication", &notes), !standbys.rows.isEmpty {
            let children = standbys.rows.map { row in
                DatabaseOverview.Node(id: (row["client_addr"] ?? "") + (row["application_name"] ?? ""),
                                      name: [row["application_name"], row["client_addr"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                                      role: "standby", health: row["state"] == "streaming" ? .good : .warning,
                                      details: [row["state"], row["sync_state"], row.number("lag").map { "replay lag \(OverviewFormat.duration($0))" }].compactMap { $0 })
            }
            overview.nodes = [DatabaseOverview.Node(id: "primary", name: String(localized: "this server"), role: "primary", health: .good,
                                                    details: ["\(children.count) standbys"], children: children)]
        }

        if let running = await rows("""
            SELECT pid, extract(epoch FROM now() - coalesce(query_start, xact_start)) AS seconds, state, usename, datname,
                   coalesce(host(client_addr), 'local') AS client, coalesce(wait_event_type || ': ' || wait_event, '') AS waiting,
                   array_to_string(pg_blocking_pids(pid), ', ') AS blocked_by, left(query, 4000) AS query
            FROM pg_stat_activity
            WHERE state IS DISTINCT FROM 'idle' AND pid <> pg_backend_pid() AND backend_type = 'client backend'
            ORDER BY seconds DESC NULLS LAST
            """, "pg_stat_activity", &notes) {
            overview.operations = DatabaseOverview.Operations(
                columns: ["Running", "State", "User", "Database", "Client", "Waiting", "Blocked by", "Query"],
                rows: running.rows.map { row in
                    let text = row["query"] ?? ""
                    return DatabaseOverview.Operation(id: row["pid"] ?? "", seconds: row.number("seconds"),
                                                      cells: [OverviewFormat.duration(row.number("seconds")), row["state"] ?? "", row["usename"] ?? "", row["datname"] ?? "",
                                                              row["client"] ?? "", row["waiting"] ?? "", row["blocked_by"] ?? "", Self.oneLine(text)],
                                                      text: text)
                })
        }
        if let largest = await rows("""
            SELECT schemaname || '.' || relname AS name, pg_size_pretty(pg_total_relation_size(relid)) AS size,
                   n_live_tup AS rows, n_dead_tup AS dead, seq_scan, coalesce(idx_scan, 0) AS idx_scan,
                   coalesce(to_char(greatest(last_vacuum, last_autovacuum), 'YYYY-MM-DD HH24:MI'), '') AS vacuumed
            FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 20
            """, "pg_stat_user_tables", &notes) {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Largest tables"),
                                                          columns: ["Table", "Size", "Rows", "Dead rows", "Sequential scans", "Index scans", "Vacuumed"],
                                                          rows: largest.rows.map { row in ["name", "size", "rows", "dead", "seq_scan", "idx_scan", "vacuumed"].map { row[$0] ?? "" } }))
        }
        // pg_stat_statements, where the extension is there: the statements that took the most time.
        var ignored: [String] = []
        if let statements = await rows("""
            SELECT calls, round(total_exec_time::numeric) AS total_ms, round(mean_exec_time::numeric, 1) AS mean_ms, rows, left(query, 300) AS query
            FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 20
            """, "pg_stat_statements", &ignored) {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Slowest statements"),
                                                          columns: ["Total, ms", "Mean, ms", "Calls", "Rows", "Statement"],
                                                          rows: statements.rows.map { row in ["total_ms", "mean_ms", "calls", "rows", "query"].map { Self.oneLine(row[$0] ?? "") } }))
        } else {
            notes.append(String(localized: "Slowest statements need the pg_stat_statements extension."))
        }
        overview.notes = notes
        return overview
    }

    // MARK: MySQL, MariaDB

    private func mysqlOverview() async -> DatabaseOverview {
        typealias Metric = DatabaseOverview.Metric
        var overview = DatabaseOverview(title: title(version?.lowercased().contains("mariadb") == true ? "MariaDB" : "MySQL"))
        var notes: [String] = []
        let status = await rows("SHOW GLOBAL STATUS", "SHOW GLOBAL STATUS", &notes, maxRows: 2000)?.pairs("variable_name", "value") ?? [:]
        let variables = await rows("""
            SHOW GLOBAL VARIABLES WHERE Variable_name IN ('max_connections', 'innodb_buffer_pool_size', 'version_comment', 'long_query_time')
            """, "SHOW GLOBAL VARIABLES", &notes)?.pairs("variable_name", "value") ?? [:]
        if let connected = status.number("Threads_connected") {
            let max = variables.number("max_connections")
            overview.metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(connected), detail: max.map { "of \(OverviewFormat.count($0))" },
                                           tone: (max.map { connected / $0 } ?? 0) > 0.8 ? .warning : .normal, fill: max.map { connected / $0 }, amount: connected))
        }
        if let running = status.number("Threads_running") { overview.metrics.append(Metric("conn.active", "Active", OverviewFormat.count(running), amount: running)) }
        if let waits = status.number("Innodb_row_lock_current_waits") {
            overview.metrics.append(Metric("queue", "Waiting for locks", OverviewFormat.count(waits), tone: waits > 0 ? .warning : .normal, amount: waits))
        }
        for (key, id, title) in [("Com_select", "op.select", "Selects"), ("Com_insert", "op.insert", "Inserts"), ("Com_update", "op.update", "Updates"),
                                 ("Com_delete", "op.delete", "Deletes"), ("Questions", "op.questions", "Statements")] {
            if let value = status.number(key) { overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start", counter: value)) }
        }
        if let slow = status.number("Slow_queries") {
            overview.metrics.append(Metric("slow", "Slow queries", OverviewFormat.count(slow),
                                           detail: variables["long_query_time"].map { "longer than \($0) s, since start" }, tone: slow > 0 ? .warning : .normal, counter: slow))
        }
        if let data = status.number("Innodb_buffer_pool_bytes_data"), let size = variables.number("innodb_buffer_pool_size"), size > 0 {
            overview.metrics.append(Metric("mem.pool", "Buffer pool", OverviewFormat.bytes(data), detail: "of \(OverviewFormat.bytes(size))", fill: data / size, amount: data))
        }
        if let requests = status.number("Innodb_buffer_pool_read_requests"), let reads = status.number("Innodb_buffer_pool_reads"), requests > 0, reads <= requests {
            let ratio = 1 - reads / requests
            overview.metrics.append(Metric("cachehit", "Cache hits", OverviewFormat.percent(ratio), detail: "reads found in the buffer pool",
                                           tone: ratio < 0.9 ? .warning : .normal, fill: ratio))
        }
        if let received = status.number("Bytes_received") { overview.metrics.append(Metric("net.in", "Network in", OverviewFormat.bytes(received), detail: "since start", counter: received)) }
        if let sent = status.number("Bytes_sent") { overview.metrics.append(Metric("net.out", "Network out", OverviewFormat.bytes(sent), detail: "since start", counter: sent)) }
        if let uptime = status.number("Uptime") { overview.metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime), detail: variables["version_comment"])) }

        // Replication: the source this server follows; Galera's cluster where it is one.
        var ignored: [String] = []
        let replica = await rows("SHOW REPLICA STATUS", "SHOW REPLICA STATUS", &ignored)
        let followed = (replica?.rows.isEmpty == false ? replica : await rows("SHOW SLAVE STATUS", "SHOW SLAVE STATUS", &ignored))?.first ?? [:]
        let source = followed["source_host"] ?? followed["master_host"]
        if let source {
            let io = followed["replica_io_running"] ?? followed["slave_io_running"]
            let sql = followed["replica_sql_running"] ?? followed["slave_sql_running"]
            let behind = followed.number("seconds_behind_source") ?? followed.number("seconds_behind_master")
            let error = followed["last_error"].flatMap { $0.isEmpty ? nil : $0 }
            overview.nodes = [DatabaseOverview.Node(id: "source", name: source + (followed["source_port"] ?? followed["master_port"]).map { ":\($0)" }!, role: "source",
                                                    health: io == "Yes" ? .good : .bad, details: [],
                                                    children: [DatabaseOverview.Node(id: "self", name: String(localized: "this server"), role: "replica",
                                                                                     health: io == "Yes" && sql == "Yes" ? ((behind ?? 0) > 60 ? .warning : .good) : .bad,
                                                                                     details: ["IO \(io ?? "?")", "SQL \(sql ?? "?")", behind.map { "behind \(OverviewFormat.duration($0))" }, error]
                                                                                        .compactMap { $0 })])]
        } else if let size = status.number("wsrep_cluster_size"), size > 0 {
            overview.nodes = [DatabaseOverview.Node(id: "galera", name: status["wsrep_cluster_state_uuid"].map { String($0.prefix(8)) } ?? "Galera", role: "Galera",
                                                    health: status["wsrep_cluster_status"] == "Primary" ? .good : .bad,
                                                    details: ["\(Int(size)) nodes", status["wsrep_local_state_comment"].map { "this node \($0)" }].compactMap { $0 })]
        } else if let replicas = await rows("SHOW REPLICAS", "SHOW REPLICAS", &ignored), !replicas.rows.isEmpty {
            overview.nodes = [DatabaseOverview.Node(id: "source", name: String(localized: "this server"), role: "source", health: .good,
                                                    details: [DatabaseOverview.count(replicas.rows.count, "replica")],
                                                    children: replicas.rows.map { row in
                                                        DatabaseOverview.Node(id: row["server_id"] ?? UUID().uuidString, name: [row["host"], row["port"]].compactMap { $0 }.joined(separator: ":"),
                                                                              role: "replica", health: .unknown, details: row["server_id"].map { ["server \($0)"] } ?? [])
                                                    })]
        }

        if let running = await rows("""
            SELECT ID AS id, TIME AS seconds, USER AS user, HOST AS host, DB AS db, COMMAND AS command, STATE AS state, LEFT(INFO, 4000) AS info
            FROM information_schema.PROCESSLIST
            WHERE COMMAND NOT IN ('Sleep', 'Daemon', 'Binlog Dump', 'Binlog Dump GTID') AND ID <> CONNECTION_ID()
            ORDER BY TIME DESC
            """, "PROCESSLIST", &notes) {
            overview.operations = DatabaseOverview.Operations(
                columns: ["Running", "Command", "State", "User", "Database", "Client", "Query"],
                rows: running.rows.map { row in
                    let text = row["info"] ?? ""
                    return DatabaseOverview.Operation(id: row["id"] ?? "", seconds: row.number("seconds"),
                                                      cells: [OverviewFormat.duration(row.number("seconds")), row["command"] ?? "", row["state"] ?? "", row["user"] ?? "",
                                                              row["db"] ?? "", row["host"] ?? "", Self.oneLine(text)],
                                                      text: text)
                })
        }
        if let largest = await rows("""
            SELECT CONCAT(TABLE_SCHEMA, '.', TABLE_NAME) AS name, DATA_LENGTH + INDEX_LENGTH AS bytes, TABLE_ROWS AS row_estimate,
                   DATA_LENGTH AS data, INDEX_LENGTH AS idx, ENGINE AS engine
            FROM information_schema.TABLES
            WHERE TABLE_SCHEMA NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys') AND TABLE_TYPE = 'BASE TABLE'
            ORDER BY DATA_LENGTH + INDEX_LENGTH DESC LIMIT 20
            """, "information_schema.TABLES", &notes) {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Largest tables"), columns: ["Table", "Size", "Rows (estimate)", "Data", "Indexes", "Engine"],
                                                          rows: largest.rows.map { row in
                                                              [row["name"] ?? "", OverviewFormat.bytes(row.number("bytes")), row["row_estimate"] ?? "",
                                                               OverviewFormat.bytes(row.number("data")), OverviewFormat.bytes(row.number("idx")), row["engine"] ?? ""]
                                                          }))
        }
        if let statements = await rows("""
            SELECT ROUND(SUM_TIMER_WAIT / 1e9) AS total_ms, ROUND(AVG_TIMER_WAIT / 1e9, 1) AS mean_ms, COUNT_STAR AS calls, SUM_ROWS_SENT AS row_count,
                   LEFT(DIGEST_TEXT, 300) AS query
            FROM performance_schema.events_statements_summary_by_digest ORDER BY SUM_TIMER_WAIT DESC LIMIT 20
            """, "performance_schema", &ignored), !statements.rows.isEmpty {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Slowest statements"), columns: ["Total, ms", "Mean, ms", "Calls", "Rows", "Statement"],
                                                          rows: statements.rows.map { row in ["total_ms", "mean_ms", "calls", "row_count", "query"].map { Self.oneLine(row[$0] ?? "") } }))
        }
        overview.notes = notes
        return overview
    }

    // MARK: SQL Server

    private func sqlServerOverview() async -> DatabaseOverview {
        typealias Metric = DatabaseOverview.Metric
        var overview = DatabaseOverview(title: title("SQL Server"))
        var notes: [String] = []
        if let product = await rows("SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64)) AS version, CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition",
                                    "SERVERPROPERTY", &notes)?.first, let version = product["version"] {
            overview.title = "SQL Server \(version)" + (product["edition"].map { " · \($0)" } ?? "")
        }
        let counters = await rows("""
            SELECT RTRIM(counter_name) AS name, cntr_value AS value FROM sys.dm_os_performance_counters
            WHERE counter_name IN ('Batch Requests/sec', 'Transactions/sec', 'User Connections', 'Page life expectancy',
                                   'Total Server Memory (KB)', 'Target Server Memory (KB)', 'Processes blocked', 'Lock Waits/sec')
              AND (instance_name = '' OR instance_name = '_Total')
            """, "sys.dm_os_performance_counters", &notes)?.pairs("name", "value") ?? [:]
        let settings = await rows("SELECT CAST(value_in_use AS bigint) AS max FROM sys.configurations WHERE name = 'user connections'", "sys.configurations", &notes)?.first ?? [:]
        if let users = counters.number("User Connections") {
            let max = settings.number("max").flatMap { $0 > 0 ? $0 : 32_767 }
            overview.metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(users), detail: max.map { "of \(OverviewFormat.count($0))" },
                                           fill: max.map { users / $0 }, amount: users))
        }
        let requests = await rows("SELECT count(*) AS active FROM sys.dm_exec_requests r JOIN sys.dm_exec_sessions s ON r.session_id = s.session_id WHERE s.is_user_process = 1",
                                  "sys.dm_exec_requests", &notes)?.first ?? [:]
        if let active = requests.number("active") { overview.metrics.append(Metric("conn.active", "Active", OverviewFormat.count(active), amount: active)) }
        if let blocked = counters.number("Processes blocked") {
            overview.metrics.append(Metric("queue", "Blocked", OverviewFormat.count(blocked), tone: blocked > 0 ? .warning : .normal, amount: blocked))
        }
        // The "/sec" counters are totals since start: the page turns them into rates.
        if let batches = counters.number("Batch Requests/sec") { overview.metrics.append(Metric("op.batches", "Batches", OverviewFormat.count(batches), detail: "since start", counter: batches)) }
        if let transactions = counters.number("Transactions/sec") {
            overview.metrics.append(Metric("op.transactions", "Transactions", OverviewFormat.count(transactions), detail: "since start", counter: transactions))
        }
        if let total = counters.number("Total Server Memory (KB)") {
            let target = counters.number("Target Server Memory (KB)")
            overview.metrics.append(Metric("mem.total", "Memory", OverviewFormat.bytes(total * 1024), detail: target.map { "target \(OverviewFormat.bytes($0 * 1024))" },
                                           fill: target.flatMap { $0 > 0 ? total / $0 : nil }, amount: total * 1024))
        }
        if let life = counters.number("Page life expectancy") {
            overview.metrics.append(Metric("ple", "Page life expectancy", OverviewFormat.duration(life), detail: "how long a page stays in memory",
                                           tone: life < 300 ? .warning : .normal))
        }
        if let uptime = await rows("SELECT DATEDIFF(second, sqlserver_start_time, SYSDATETIME()) AS uptime FROM sys.dm_os_sys_info", "sys.dm_os_sys_info", &notes)?.first.number("uptime") {
            overview.metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime)))
        }
        var ignored: [String] = []
        if let groups = await rows("""
            SELECT ag.name AS ag, ar.replica_server_name AS replica, ars.role_desc AS role, ars.synchronization_health_desc AS health,
                   ars.connected_state_desc AS connected
            FROM sys.availability_groups ag
            JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
            LEFT JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id
            """, "availability groups", &ignored), !groups.rows.isEmpty {
            let byGroup = Dictionary(grouping: groups.rows) { $0["ag"] ?? "" }
            overview.nodes = byGroup.keys.sorted().map { name in
                let replicas = byGroup[name] ?? []
                return DatabaseOverview.Node(id: name, name: name, role: "availability group",
                                             health: replicas.allSatisfy { $0["health"] == "HEALTHY" } ? .good : .warning,
                                             details: [DatabaseOverview.count(replicas.count, "replica")],
                                             children: replicas.map { row in
                                                 DatabaseOverview.Node(id: name + "/" + (row["replica"] ?? ""), name: row["replica"] ?? "", role: row["role"] ?? "?",
                                                                       health: row["health"] == "HEALTHY" ? .good : row["health"] == nil ? .unknown : .warning,
                                                                       details: [row["health"], row["connected"]].compactMap { $0 })
                                             })
            }
        }
        if let running = await rows("""
            SELECT r.session_id AS id, r.total_elapsed_time / 1000.0 AS seconds, r.status AS status, s.login_name AS login, DB_NAME(r.database_id) AS db,
                   s.host_name AS host, ISNULL(r.wait_type, '') AS wait, r.blocking_session_id AS blocker, LEFT(t.text, 4000) AS query
            FROM sys.dm_exec_requests r
            JOIN sys.dm_exec_sessions s ON r.session_id = s.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
            WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
            ORDER BY r.total_elapsed_time DESC
            """, "sys.dm_exec_requests", &notes) {
            overview.operations = DatabaseOverview.Operations(
                columns: ["Running", "Status", "Login", "Database", "Client", "Waiting", "Blocked by", "Query"],
                rows: running.rows.map { row in
                    let text = row["query"] ?? ""
                    let blocker = row["blocker"].flatMap { $0 == "0" ? nil : $0 } ?? ""
                    return DatabaseOverview.Operation(id: row["id"] ?? "", seconds: row.number("seconds"),
                                                      cells: [OverviewFormat.duration(row.number("seconds")), row["status"] ?? "", row["login"] ?? "", row["db"] ?? "",
                                                              row["host"] ?? "", row["wait"] ?? "", blocker, Self.oneLine(text)],
                                                      text: text)
                })
        }
        if let sizes = await rows("""
            SELECT DB_NAME(database_id) AS name, SUM(CAST(size AS bigint)) * 8192 AS bytes,
                   SUM(CASE WHEN type_desc = 'LOG' THEN CAST(size AS bigint) ELSE 0 END) * 8192 AS log
            FROM sys.master_files GROUP BY database_id ORDER BY bytes DESC
            """, "sys.master_files", &notes) {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Databases"), columns: ["Database", "Size", "Log"],
                                                          rows: sizes.rows.map { [$0["name"] ?? "", OverviewFormat.bytes($0.number("bytes")), OverviewFormat.bytes($0.number("log"))] }))
        }
        if let statements = await rows("""
            SELECT TOP 20 qs.total_elapsed_time / 1000 AS total_ms, qs.total_elapsed_time / 1000.0 / qs.execution_count AS mean_ms,
                   qs.execution_count AS calls, qs.total_rows AS row_count, LEFT(t.text, 300) AS query
            FROM sys.dm_exec_query_stats qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) t
            ORDER BY qs.total_elapsed_time DESC
            """, "sys.dm_exec_query_stats", &ignored), !statements.rows.isEmpty {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Slowest statements"), columns: ["Total, ms", "Mean, ms", "Calls", "Rows", "Statement"],
                                                          rows: statements.rows.map { row in
                                                              [row["total_ms"] ?? "", row.number("mean_ms").map { String(format: "%.1f", $0) } ?? "", row["calls"] ?? "",
                                                               row["row_count"] ?? "", Self.oneLine(row["query"] ?? "")]
                                                          }))
        }
        overview.notes = notes
        return overview
    }

    // MARK: ClickHouse

    private func clickHouseOverview() async -> DatabaseOverview {
        typealias Metric = DatabaseOverview.Metric
        var overview = DatabaseOverview(title: title("ClickHouse"))
        var notes: [String] = []
        let metrics = await rows("""
            SELECT metric, toString(value) AS value FROM system.metrics
            WHERE metric IN ('Query', 'TCPConnection', 'HTTPConnection', 'MySQLConnection', 'PostgreSQLConnection', 'InterserverConnection', 'MemoryTracking', 'Merge')
            """, "system.metrics", &notes)?.pairs("metric", "value") ?? [:]
        let asynchronous = await rows("""
            SELECT metric, toString(value) AS value FROM system.asynchronous_metrics
            WHERE metric IN ('Uptime', 'OSMemoryTotal', 'MaxPartCountForPartition', 'NumberOfTables', 'TotalBytesOfMergeTreeTables', 'TotalRowsOfMergeTreeTables')
            """, "system.asynchronous_metrics", &notes)?.pairs("metric", "value") ?? [:]
        let events = await rows("""
            SELECT event, toString(value) AS value FROM system.events
            WHERE event IN ('SelectQuery', 'InsertQuery', 'FailedQuery', 'InsertedRows', 'SelectedRows', 'NetworkReceiveBytes', 'NetworkSendBytes')
            """, "system.events", &notes)?.pairs("event", "value") ?? [:]
        let connections = ["TCPConnection", "HTTPConnection", "MySQLConnection", "PostgreSQLConnection"].compactMap { metrics.number($0) }.reduce(0, +)
        overview.metrics.append(Metric("conn.current", "Connections", OverviewFormat.count(connections), amount: connections))
        if let queries = metrics.number("Query") { overview.metrics.append(Metric("conn.active", "Running queries", OverviewFormat.count(queries), amount: queries)) }
        if let memory = metrics.number("MemoryTracking") {
            let total = asynchronous.number("OSMemoryTotal")
            overview.metrics.append(Metric("mem.tracked", "Memory", OverviewFormat.bytes(memory), detail: total.map { "of \(OverviewFormat.bytes($0)) on the host" },
                                           fill: total.flatMap { $0 > 0 ? memory / $0 : nil }, amount: memory))
        }
        for (key, id, title) in [("SelectQuery", "op.select", "Selects"), ("InsertQuery", "op.insert", "Inserts"), ("FailedQuery", "op.failed", "Failed")] {
            if let value = events.number(key) { overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start", counter: value)) }
        }
        for (key, id, title) in [("SelectedRows", "rows.read", "Rows read"), ("InsertedRows", "rows.inserted", "Rows inserted")] {
            if let value = events.number(key) { overview.metrics.append(Metric(id, title, OverviewFormat.count(value), detail: "since start", counter: value)) }
        }
        if let received = events.number("NetworkReceiveBytes") { overview.metrics.append(Metric("net.in", "Network in", OverviewFormat.bytes(received), detail: "since start", counter: received)) }
        if let sent = events.number("NetworkSendBytes") { overview.metrics.append(Metric("net.out", "Network out", OverviewFormat.bytes(sent), detail: "since start", counter: sent)) }
        if let merges = metrics.number("Merge") { overview.metrics.append(Metric("merges", "Merges", OverviewFormat.count(merges), amount: merges)) }
        if let parts = asynchronous.number("MaxPartCountForPartition") {
            overview.metrics.append(Metric("parts", "Most parts in a partition", OverviewFormat.count(parts), detail: "inserts slow down past 300",
                                           tone: parts > 300 ? .bad : parts > 150 ? .warning : .normal))
        }
        if let bytes = asynchronous.number("TotalBytesOfMergeTreeTables") {
            overview.metrics.append(Metric("size", "MergeTree data", OverviewFormat.bytes(bytes), detail: asynchronous.number("TotalRowsOfMergeTreeTables").map { "\(OverviewFormat.count($0)) rows" }))
        }
        if let uptime = asynchronous.number("Uptime") { overview.metrics.append(Metric("uptime", "Uptime", OverviewFormat.duration(uptime))) }

        // Clusters as configured: each shard with its replicas, and whether this server has seen errors reaching them.
        if let clusters = await rows("""
            SELECT cluster, shard_num, replica_num, host_name, port, is_local, errors_count FROM system.clusters ORDER BY cluster, shard_num, replica_num
            """, "system.clusters", &notes), !clusters.rows.isEmpty {
            let byCluster = Dictionary(grouping: clusters.rows) { $0["cluster"] ?? "" }
            overview.nodes = byCluster.keys.sorted().map { cluster in
                let byShard = Dictionary(grouping: byCluster[cluster] ?? []) { Int($0["shard_num"] ?? "") ?? 0 }
                let shards = byShard.keys.sorted().map { shard in
                    let replicas = (byShard[shard] ?? []).map { row in
                        let errors = row.number("errors_count") ?? 0
                        return DatabaseOverview.Node(id: "\(cluster)/\(shard)/\(row["replica_num"] ?? "")", name: "\(row["host_name"] ?? ""):\(row["port"] ?? "")",
                                                     role: "replica \(row["replica_num"] ?? "")", health: errors > 0 ? .warning : .good,
                                                     details: [row["is_local"] == "1" ? "this server" : nil, errors > 0 ? "\(Int(errors)) errors" : nil].compactMap { $0 })
                    }
                    return DatabaseOverview.Node(id: "\(cluster)/\(shard)", name: "shard \(shard)", role: "shard",
                                                 health: replicas.contains { $0.health == .warning } ? .warning : .good, details: [DatabaseOverview.count(replicas.count, "replica")], children: replicas)
                }
                return DatabaseOverview.Node(id: cluster, name: cluster, role: "cluster", health: shards.contains { $0.health == .warning } ? .warning : .good,
                                             details: [DatabaseOverview.count(shards.count, "shard")], children: shards)
            }
        }
        if let replicas = await rows("""
            SELECT database || '.' || table AS name, is_readonly, absolute_delay, queue_size, active_replicas, total_replicas
            FROM system.replicas ORDER BY absolute_delay DESC LIMIT 50
            """, "system.replicas", &notes), !replicas.rows.isEmpty {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Replicated tables"), columns: ["Table", "Read-only", "Delay, s", "Queue", "Replicas"],
                                                          rows: replicas.rows.map { row in
                                                              [row["name"] ?? "", row["is_readonly"] == "1" ? "yes" : "", row["absolute_delay"] ?? "", row["queue_size"] ?? "",
                                                               "\(row["active_replicas"] ?? "?") of \(row["total_replicas"] ?? "?")"]
                                                          }))
        }
        if let running = await rows("""
            SELECT query_id, elapsed, user, current_database AS db, address, read_rows, memory_usage, left(query, 4000) AS query
            FROM system.processes WHERE query_id != queryID() ORDER BY elapsed DESC
            """, "system.processes", &notes) {
            overview.operations = DatabaseOverview.Operations(
                columns: ["Running", "User", "Database", "Client", "Rows read", "Memory", "Query"],
                rows: running.rows.map { row in
                    let text = row["query"] ?? ""
                    return DatabaseOverview.Operation(id: row["query_id"] ?? "", seconds: row.number("elapsed"),
                                                      cells: [OverviewFormat.duration(row.number("elapsed")), row["user"] ?? "", row["db"] ?? "", row["address"] ?? "",
                                                              OverviewFormat.count(row.number("read_rows")), OverviewFormat.bytes(row.number("memory_usage")), Self.oneLine(text)],
                                                      text: text)
                })
        }
        if let largest = await rows("""
            SELECT database || '.' || table AS name, sum(bytes_on_disk) AS bytes, sum(rows) AS row_count, count() AS part_count,
                   sum(data_uncompressed_bytes) AS raw
            FROM system.parts WHERE active GROUP BY database, table ORDER BY bytes DESC LIMIT 20
            """, "system.parts", &notes) {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Largest tables"), columns: ["Table", "On disk", "Uncompressed", "Rows", "Parts"],
                                                          rows: largest.rows.map { row in
                                                              [row["name"] ?? "", OverviewFormat.bytes(row.number("bytes")), OverviewFormat.bytes(row.number("raw")),
                                                               OverviewFormat.count(row.number("row_count")), row["part_count"] ?? ""]
                                                          }))
        }
        var ignored: [String] = []
        if let statements = await rows("""
            SELECT round(sum(query_duration_ms)) AS total_ms, round(avg(query_duration_ms), 1) AS mean_ms, count() AS calls, sum(read_rows) AS row_count,
                   left(any(query), 300) AS query
            FROM system.query_log
            WHERE type = 'QueryFinish' AND event_time > now() - INTERVAL 1 HOUR
            GROUP BY normalized_query_hash ORDER BY total_ms DESC LIMIT 20
            """, "system.query_log", &ignored), !statements.rows.isEmpty {
            overview.tables.append(DatabaseOverview.Table(title: String(localized: "Slowest statements in the last hour"), columns: ["Total, ms", "Mean, ms", "Calls", "Rows read", "Statement"],
                                                          rows: statements.rows.map { row in ["total_ms", "mean_ms", "calls", "row_count", "query"].map { Self.oneLine(row[$0] ?? "") } }))
        }
        overview.notes = notes
        return overview
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
