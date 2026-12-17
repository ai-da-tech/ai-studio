import Databases
import Foundation

/// What sql_status, sql_slow_queries and sql_errors read: each engine's own views of itself, every statement a SELECT
/// or SHOW sent the read-only way sql_query is. A view that isn't there, or that the user may not read, becomes a note
/// naming it and how to have it; the rest is answered.
struct SQLHealth: Sendable {
    typealias Row = HealthShape.Row
    let engine: SQLConnection.Engine
    /// A statement's rows by lowercased column name.
    let run: @Sendable (String) async throws -> [Row]

    func status(minSeconds: Double) async -> [String: Any] {
        var answer: [String: Any]
        switch engine {
        case .postgres: answer = await postgresStatus(minSeconds)
        case .mysql: answer = await mysqlStatus(minSeconds)
        case .mssql: answer = await sqlServerStatus(minSeconds)
        case .clickhouse: answer = await clickHouseStatus(minSeconds)
        case .redis: answer = ["notes": ["Redis has a server of its own: redis_status."]]
        }
        answer["engine"] = engine.title
        return answer
    }

    func slowQueries(_ period: ToolPeriod, _ options: HealthShape.Options) async -> [String: Any] {
        var answer: [String: Any]
        switch engine {
        case .postgres: answer = await postgresSlow(period, options)
        case .mysql: answer = await mysqlSlow(period, options)
        case .mssql: answer = await sqlServerSlow(period, options)
        case .clickhouse: answer = await clickHouseSlow(period, options)
        case .redis: answer = [:]
        }
        answer["engine"] = engine.title
        answer["period"] = period.json
        answer["min_ms"] = HealthShape.round(options.minMS)
        return answer
    }

    func errors(_ period: ToolPeriod, limit: Int, warnings: Bool) async -> [String: Any] {
        var answer: [String: Any]
        switch engine {
        case .postgres: answer = await postgresErrors(period, limit: limit, warnings: warnings)
        case .mysql: answer = await mysqlErrors(period, limit: limit, warnings: warnings)
        case .mssql: answer = await sqlServerErrors(period, limit: limit)
        case .clickhouse: answer = await clickHouseErrors(period, limit: limit)
        case .redis: answer = [:]
        }
        answer["engine"] = engine.title
        answer["period"] = period.json
        return answer
    }

    // MARK: Reading

    /// The rows of `sql`, or nil with a note: what wasn't read, why, and how to have it when that is known.
    func rows(_ sql: String, _ what: String, _ notes: inout [String], hint: String? = nil) async -> [Row]? {
        do {
            return try await run(sql)
        } catch {
            notes.append("\(what) wasn't read: \(HealthShape.cut(error.localizedDescription, 240) ?? "")" + (hint.map { ". \($0)" } ?? ""))
            return nil
        }
    }

    /// The rows of `sql`, nothing when it fails: for what only some versions have.
    func optional(_ sql: String) async -> [Row]? { try? await run(sql) }

    static func pairs(_ rows: [Row]?, _ key: String, _ value: String) -> Row {
        var pairs: Row = [:]
        for row in rows ?? [] { if let name = row[key], let text = row[value] { pairs[name] = text } }
        return pairs
    }

    static func epoch(_ date: Date) -> Int { Int(date.timeIntervalSince1970.rounded(.down)) }
    static func epochUp(_ date: Date) -> Int { Int(date.timeIntervalSince1970.rounded(.up)) }

    static func statement(_ row: Row, keys: [(String, String)], query: String = "query", extra: KeyValuePairs<String, Any?> = [:]) -> [String: Any] {
        var object = HealthShape.object(extra)
        for (column, key) in keys { if let value = HealthShape.round(row[column]) { object[key] = value } }
        if let text = HealthShape.cut(row[query]) { object["query"] = text }
        return object
    }

    // MARK: PostgreSQL

    private func postgresStatus(_ minSeconds: Double) async -> [String: Any] {
        var notes: [String] = []
        let server = await rows("""
            SELECT current_setting('server_version') AS version, extract(epoch FROM now() - pg_postmaster_start_time()) AS uptime,
                   current_database() AS db, pg_database_size(current_database()) AS bytes, current_setting('max_connections') AS max,
                   pg_is_in_recovery() AS recovery, (SELECT max(age(datfrozenxid)) FROM pg_database) AS xid_age
            """, "The server's version and size", &notes)?.first ?? [:]
        let states = await rows("""
            SELECT coalesce(state, 'unknown') AS state, count(*) AS n FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1
            """, "pg_stat_activity", &notes) ?? []
        let running = await postgresRunning(minSeconds, &notes)
        let blocked = await rows("""
            SELECT pid, array_to_string(pg_blocking_pids(pid), ',') AS blocked_by, extract(epoch FROM now() - coalesce(state_change, query_start)) AS waiting,
                   wait_event_type || ': ' || wait_event AS wait, usename AS usr, left(query, 1000) AS query
            FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0 ORDER BY waiting DESC NULLS LAST LIMIT 20
            """, "Blocked sessions", &notes) ?? []
        // The heads of the chains: sessions that block others and wait for no one, often idle in a transaction.
        let blockers = Set(blocked.flatMap { ($0["blocked_by"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } })
            .subtracting(blocked.compactMap { $0["pid"] }).filter { Int($0) != nil }
        var heads: [Row] = []
        if !blockers.isEmpty {
            heads = await rows("""
                SELECT pid, state, usename AS usr, extract(epoch FROM now() - xact_start) AS xact, left(query, 1000) AS query
                FROM pg_stat_activity WHERE pid IN (\(blockers.sorted().joined(separator: ", ")))
                """, "Blocking sessions", &notes) ?? []
        }
        let locks = await rows("SELECT count(*) FILTER (WHERE NOT granted) AS waiting, count(*) AS held FROM pg_locks", "pg_locks", &notes)?.first ?? [:]
        let database = await rows("""
            SELECT xact_commit AS commits, xact_rollback AS rollbacks, blks_hit AS hit, blks_read AS disk_read, deadlocks, conflicts, temp_files, temp_bytes,
                   extract(epoch FROM stats_reset) AS reset
            FROM pg_stat_database WHERE datname = current_database()
            """, "pg_stat_database", &notes)?.first ?? [:]

        var replication: [String: Any]
        if server["recovery"] == "true" {
            let receiver = await rows("""
                SELECT extract(epoch FROM now() - pg_last_xact_replay_timestamp()) AS lag,
                       pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS replay_bytes,
                       (SELECT status FROM pg_stat_wal_receiver) AS status, (SELECT sender_host FROM pg_stat_wal_receiver) AS sender
                """, "pg_stat_wal_receiver", &notes)?.first ?? [:]
            replication = HealthShape.object(["role": "standby", "primary": receiver["sender"], "receiver": receiver["status"] ?? "not streaming",
                                              "replay_lag_s": HealthShape.round(receiver["lag"]), "replay_behind_bytes": HealthShape.round(receiver["replay_bytes"])])
        } else {
            let standbys = await rows("""
                SELECT application_name AS name, client_addr AS addr, state, sync_state, extract(epoch FROM replay_lag) AS lag,
                       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS behind
                FROM pg_stat_replication
                """, "pg_stat_replication", &notes) ?? []
            let slots = await rows("""
                SELECT slot_name AS name, slot_type AS type, active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained FROM pg_replication_slots
                """, "pg_replication_slots", &notes) ?? []
            replication = HealthShape.object([
                "role": "primary",
                "standbys": standbys.map { row in
                    HealthShape.object(["name": row["name"], "address": row["addr"], "state": row["state"], "sync": row["sync_state"],
                                        "replay_lag_s": HealthShape.round(row["lag"]), "behind_bytes": HealthShape.round(row["behind"])])
                },
                "slots": slots.isEmpty ? nil : slots.prefix(20).map { row in
                    HealthShape.object(["name": row["name"], "type": row["type"], "active": row["active"] == "true", "retained_wal_bytes": HealthShape.round(row["retained"])])
                },
            ])
        }
        let byState = Dictionary(states.map { ($0["state"] ?? "unknown", Int(HealthShape.number($0["n"]) ?? 0)) }, uniquingKeysWith: +)
        let total = Double(byState.values.reduce(0, +))
        let hit = HealthShape.number(database["hit"]), read = HealthShape.number(database["disk_read"])
        return HealthShape.object([
            "version": server["version"],
            "uptime_s": HealthShape.round(server["uptime"]),
            "database": server["db"],
            "database_bytes": HealthShape.round(server["bytes"]),
            "connections": HealthShape.object(["total": Int(total), "max": HealthShape.round(server["max"]),
                                               "used_percent": HealthShape.percent(total, of: HealthShape.number(server["max"])), "by_state": byState]),
            "running": running.isEmpty ? nil : running,
            "blocked": blocked.isEmpty ? nil : blocked.map { row in
                Self.statement(row, keys: [("waiting", "waiting_s")], extra: ["pid": row["pid"], "blocked_by": row["blocked_by"], "wait": row["wait"], "user": row["usr"]])
            },
            "blocking": heads.isEmpty ? nil : heads.map { row in
                Self.statement(row, keys: [("xact", "transaction_s")], extra: ["pid": row["pid"], "state": row["state"], "user": row["usr"]])
            },
            "locks": HealthShape.object(["waiting": HealthShape.round(locks["waiting"]), "held": HealthShape.round(locks["held"])]),
            "replication": replication,
            "cache_hit_percent": HealthShape.percent(hit, of: (hit ?? 0) + (read ?? 0)),
            "counters": HealthShape.object([
                "since": HealthShape.time(database["reset"]) ?? "the server's start",
                "commits": HealthShape.round(database["commits"]), "rollbacks": HealthShape.round(database["rollbacks"]),
                "deadlocks": HealthShape.round(database["deadlocks"]), "recovery_conflicts": HealthShape.round(database["conflicts"]),
                "temp_files": HealthShape.round(database["temp_files"]), "temp_bytes": HealthShape.round(database["temp_bytes"]),
            ]),
            "transaction_id_age": HealthShape.round(server["xid_age"]),
            "notes": notes.isEmpty ? nil : notes,
        ])
    }

    /// Statements running at least `seconds`, the longest first.
    private func postgresRunning(_ seconds: Double, _ notes: inout [String]) async -> [[String: Any]] {
        let rows = await rows("""
            SELECT pid, usename AS usr, datname AS db, state, extract(epoch FROM now() - coalesce(query_start, xact_start)) AS seconds,
                   wait_event_type || ': ' || wait_event AS wait, array_to_string(pg_blocking_pids(pid), ',') AS blocked_by, left(query, 1000) AS query
            FROM pg_stat_activity
            WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND state IS DISTINCT FROM 'idle'
              AND now() - coalesce(query_start, xact_start) >= make_interval(secs => \(seconds))
            ORDER BY seconds DESC LIMIT 20
            """, "Running statements", &notes) ?? []
        return rows.map { row in
            Self.statement(row, keys: [("seconds", "running_s")], extra: ["pid": row["pid"], "user": row["usr"], "database": row["db"], "state": row["state"],
                                                                         "wait": row["wait"], "blocked_by": row["blocked_by"]])
        }
    }

    private func postgresSlow(_ period: ToolPeriod, _ options: HealthShape.Options) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let setup = await rows("""
            SELECT (SELECT extversion FROM pg_extension WHERE extname = 'pg_stat_statements') AS extension,
                   current_setting('server_version_num') AS version_num, current_setting('log_min_duration_statement') AS log_min
            """, "Settings", &notes)?.first ?? [:]
        if setup["extension"] == nil {
            notes.append("pg_stat_statements isn't installed in this database, so there are no statement times: CREATE EXTENSION pg_stat_statements; "
                         + "it also needs shared_preload_libraries = 'pg_stat_statements' in postgresql.conf and a restart.")
        } else {
            let modern = (HealthShape.number(setup["version_num"]) ?? 0) >= 130_000
            let columns = modern ? ("total_exec_time", "mean_exec_time", "max_exec_time") : ("total_time", "mean_time", "max_time")
            let order = ["total": columns.0, "mean": columns.1, "max": columns.2, "calls": "calls"][options.order] ?? columns.0
            let statements = await rows("""
                SELECT (SELECT datname FROM pg_database d WHERE d.oid = s.dbid) AS db, (SELECT rolname FROM pg_roles r WHERE r.oid = s.userid) AS usr,
                       calls, \(columns.0) AS total_ms, \(columns.1) AS mean_ms, \(columns.2) AS max_ms, rows AS row_count,
                       shared_blks_hit AS hit, shared_blks_read AS disk_read, temp_blks_written AS temp_blocks, left(query, 1000) AS query
                FROM pg_stat_statements s WHERE \(columns.2) >= \(options.minMS)
                ORDER BY \(order) DESC LIMIT \(options.limit + 1)
                """, "pg_stat_statements", &notes,
                hint: "When it says it must be loaded via shared_preload_libraries: add pg_stat_statements there and restart") ?? []
            let reset = await optional("SELECT extract(epoch FROM stats_reset) AS reset FROM pg_stat_statements_info")?.first?["reset"]
            if statements.contains(where: { $0["query"] == "<insufficient privilege>" }) {
                notes.append("Other roles' statements show no text: that needs pg_read_all_stats (GRANT pg_read_all_stats TO the user).")
            }
            answer["cumulative"] = HealthShape.object([
                "source": "pg_stat_statements",
                "since": HealthShape.time(reset) ?? "its last reset (pg_stat_statements_info has the time from PostgreSQL 14)",
                "about": "Totals since then: pg_stat_statements keeps no times per period, so these aren't limited to it.",
                "statements": HealthShape.capped(statements, options.limit, "statements", &notes).map { row in
                    Self.statement(row, keys: [("calls", "calls"), ("total_ms", "total_ms"), ("mean_ms", "mean_ms"), ("max_ms", "max_ms"),
                                               ("row_count", "rows"), ("disk_read", "blocks_read"), ("hit", "blocks_hit"), ("temp_blocks", "temp_blocks_written")],
                                   extra: ["database": row["db"], "user": row["usr"]])
                },
            ])
        }
        // The period's own statements: those the server logged with their duration.
        let threshold = setup["log_min"] ?? "-1"
        if threshold == "-1" {
            notes.append("log_min_duration_statement is off, so the log has no slow statements of the period: ALTER SYSTEM SET log_min_duration_statement = '500ms'; SELECT pg_reload_conf();")
        } else if let log = await postgresLog(period, &notes) {
            var timed: [(at: Date, ms: Double, text: String)] = []
            for entry in log.entries where entry.level == "LOG" && period.contains(entry.time) {
                guard let match = entry.message.firstMatch(of: /^duration: ([\d.]+) ms\s+(?:statement|execute [^:]*|parse [^:]*|bind [^:]*):\s*(.*)$/),
                      let ms = Double(match.output.1), ms >= options.minMS else { continue }
                timed.append((entry.time, ms, String(match.output.2)))
            }
            let groups = Self.groups(timed.map { (key: HealthShape.normalized($0.text), at: $0.at, ms: $0.ms, example: $0.text) }, order: options.order)
            answer["in_period"] = HealthShape.object([
                "source": "server log (log_min_duration_statement = \(threshold)), \(log.read)",
                "statements": HealthShape.capped(groups, options.limit, "statements", &notes),
            ])
        }
        let running = await postgresRunning(options.minMS / 1000, &notes)
        if !running.isEmpty { answer["running_now"] = running }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    private func postgresErrors(_ period: ToolPeriod, limit: Int, warnings: Bool) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let databases = await rows("""
            SELECT datname AS db, xact_rollback AS rollbacks, deadlocks, conflicts, temp_files, temp_bytes, extract(epoch FROM stats_reset) AS reset
            FROM pg_stat_database WHERE datname IS NOT NULL AND (deadlocks > 0 OR conflicts > 0 OR temp_files > 0 OR xact_rollback > 0)
            ORDER BY deadlocks DESC, xact_rollback DESC LIMIT 20
            """, "pg_stat_database", &notes) ?? []
        answer["counters"] = HealthShape.object([
            "about": "Totals since each database's statistics were reset, or the server started; not limited to the period.",
            "databases": databases.map { row in
                HealthShape.object(["database": row["db"], "rollbacks": HealthShape.round(row["rollbacks"]), "deadlocks": HealthShape.round(row["deadlocks"]),
                                    "recovery_conflicts": HealthShape.round(row["conflicts"]), "temp_files": HealthShape.round(row["temp_files"]),
                                    "temp_bytes": HealthShape.round(row["temp_bytes"]), "since": HealthShape.time(row["reset"])])
            },
        ])
        if let log = await postgresLog(period, &notes) {
            let levels: Set<String> = warnings ? ["ERROR", "FATAL", "PANIC", "WARNING"] : ["ERROR", "FATAL", "PANIC"]
            var groups: [String: (level: String, state: String?, count: Int, first: Date, last: Date, message: String, statement: String?)] = [:]
            for entry in log.entries where levels.contains(entry.level) && period.contains(entry.time) {
                let key = entry.level + "|" + (entry.state ?? "") + "|" + HealthShape.normalized(entry.message)
                if var group = groups[key] {
                    group.count += 1
                    group.first = min(group.first, entry.time)
                    if entry.time >= group.last { group.last = entry.time; group.message = entry.message; group.statement = entry.statement ?? group.statement }
                    groups[key] = group
                } else {
                    groups[key] = (entry.level, entry.state, 1, entry.time, entry.time, entry.message, entry.statement)
                }
            }
            let sorted = groups.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.last > $1.last }
            answer["log"] = HealthShape.object([
                "source": "server log, \(log.read)",
                "errors": HealthShape.capped(sorted, limit, "kinds of errors", &notes).map { group in
                    HealthShape.object(["level": group.level, "sqlstate": group.state, "count": group.count, "first": ToolPeriod.iso(group.first),
                                        "last": ToolPeriod.iso(group.last), "message": HealthShape.cut(group.message), "statement": HealthShape.cut(group.statement)])
                },
            ])
        }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    /// The server log's entries of the period's files, where the user may read them: the tail of each of the last
    /// four files changed since the period began.
    private func postgresLog(_ period: ToolPeriod, _ notes: inout [String]) async -> (entries: [PostgresLog.Entry], read: String)? {
        let tail = 524_288
        guard let files = await rows("""
            SELECT l.name, l.size, current_setting('log_timezone') AS tz,
                   encode(pg_read_binary_file(current_setting('log_directory') || '/' || l.name, greatest(l.size - \(tail), 0), least(l.size, \(tail))), 'hex') AS tail
            FROM pg_ls_logdir() l
            WHERE l.modification >= to_timestamp(\(Self.epoch(period.start))) AND (l.name LIKE '%.log' OR l.name LIKE '%.json')
            ORDER BY l.modification DESC LIMIT 4
            """, "The server log", &notes,
            hint: "Reading it takes superuser, or pg_monitor with pg_read_server_files (GRANT pg_monitor, pg_read_server_files TO the user), and logging_collector = on")
        else { return nil }
        if files.isEmpty {
            let collector = await optional("SELECT current_setting('logging_collector') AS collector")?.first?["collector"]
            notes.append(collector == "off" ? "logging_collector is off, so PostgreSQL keeps no log files it can read: ALTER SYSTEM SET logging_collector = on, then restart."
                                             : "No log file (.log or .json) changed in the period in log_directory.")
            return ([], "no files")
        }
        var entries: [PostgresLog.Entry] = []
        for file in files {
            let zone = file["tz"].flatMap { TimeZone(identifier: $0) } ?? .gmt
            let text = PostgresLog.text(hex: file["tail"] ?? "")
            entries += PostgresLog.entries(text, json: file["name"]?.hasSuffix(".json") == true, timeZone: zone)
        }
        let cut = files.contains { (HealthShape.number($0["size"]) ?? 0) > Double(tail) }
        return (entries, "\(files.count) file\(files.count == 1 ? "" : "s")" + (cut ? ", the last 512 KB of each" : ""))
    }

    /// Timed entries grouped by statement: how many, total, mean and longest, first and last time, an example.
    static func groups(_ items: [(key: String, at: Date, ms: Double, example: String)], order: String) -> [[String: Any]] {
        var groups: [String: (count: Int, total: Double, max: Double, first: Date, last: Date, example: String)] = [:]
        for item in items {
            if var group = groups[item.key] {
                group.count += 1
                group.total += item.ms
                if item.ms > group.max { group.max = item.ms; group.example = item.example }
                group.first = min(group.first, item.at)
                group.last = max(group.last, item.at)
                groups[item.key] = group
            } else {
                groups[item.key] = (1, item.ms, item.ms, item.at, item.at, item.example)
            }
        }
        let sorted = groups.values.sorted { left, right in
            switch order {
            case "mean": left.total / Double(left.count) > right.total / Double(right.count)
            case "max": left.max > right.max
            case "calls": left.count > right.count
            default: left.total > right.total
            }
        }
        return sorted.map { group in
            HealthShape.object(["calls": group.count, "total_ms": HealthShape.round(group.total), "mean_ms": HealthShape.round(group.total / Double(group.count)),
                                "max_ms": HealthShape.round(group.max), "first": ToolPeriod.iso(group.first), "last": ToolPeriod.iso(group.last),
                                "query": HealthShape.cut(group.example)])
        }
    }

    // MARK: MySQL, MariaDB

    private func mysqlStatus(_ minSeconds: Double) async -> [String: Any] {
        var notes: [String] = []
        let variables = Self.pairs(await rows("""
            SHOW GLOBAL VARIABLES WHERE Variable_name IN ('version', 'version_comment', 'max_connections', 'read_only', 'super_read_only',
                                                          'innodb_buffer_pool_size', 'performance_schema')
            """, "SHOW GLOBAL VARIABLES", &notes), "variable_name", "value")
        let status = Self.pairs(await rows("SHOW GLOBAL STATUS", "SHOW GLOBAL STATUS", &notes), "variable_name", "value")
        let commands = await rows("SELECT COMMAND AS state, COUNT(*) AS n FROM information_schema.PROCESSLIST GROUP BY COMMAND", "PROCESSLIST", &notes) ?? []
        let running = await mysqlRunning(minSeconds, &notes)
        let sizes = await rows("""
            SELECT SUM(CASE WHEN TABLE_SCHEMA = DATABASE() THEN DATA_LENGTH + INDEX_LENGTH ELSE 0 END) AS db_bytes, SUM(DATA_LENGTH + INDEX_LENGTH) AS all_bytes,
                   DATABASE() AS db
            FROM information_schema.TABLES
            """, "information_schema.TABLES", &notes)?.first ?? [:]
        var lockNotes: [String] = []
        var waits = await rows("""
            SELECT wait_age_secs AS waiting, locked_table, waiting_pid, LEFT(waiting_query, 1000) AS waiting_query, blocking_pid, LEFT(blocking_query, 1000) AS blocking_query
            FROM sys.innodb_lock_waits ORDER BY wait_age_secs DESC LIMIT 20
            """, "sys.innodb_lock_waits", &lockNotes)
        // information_schema.INNODB_LOCK_WAITS is MariaDB's and MySQL 5.7's: on 8.0 and later it isn't there, and
        // asking for it only adds an error to the server's own counts — which sql_errors reads.
        let version = variables["version"] ?? ""
        let modernMySQL = !version.lowercased().contains("mariadb") && (Int(version.prefix { $0 != "." }) ?? 0) >= 8
        if waits == nil, modernMySQL {
            notes += lockNotes
        } else if waits == nil {
            waits = await rows("""
                SELECT TIMESTAMPDIFF(SECOND, r.trx_wait_started, NOW()) AS waiting, r.trx_mysql_thread_id AS waiting_pid, LEFT(r.trx_query, 1000) AS waiting_query,
                       b.trx_mysql_thread_id AS blocking_pid, LEFT(b.trx_query, 1000) AS blocking_query
                FROM information_schema.INNODB_LOCK_WAITS w
                JOIN information_schema.INNODB_TRX r ON r.trx_id = w.requesting_trx_id
                JOIN information_schema.INNODB_TRX b ON b.trx_id = w.blocking_trx_id
                """, "INNODB_LOCK_WAITS", &lockNotes)
            if waits == nil { notes += lockNotes }
        }
        let deadlocks = await optional("SELECT `COUNT` AS n FROM information_schema.INNODB_METRICS WHERE NAME = 'lock_deadlocks'")?.first?["n"] ?? status["Innodb_deadlocks"]

        var replication: [String: Any] = [:]
        var ignored: [String] = []
        let replica = await rows("SHOW REPLICA STATUS", "SHOW REPLICA STATUS", &ignored)
        // SHOW SLAVE STATUS only where SHOW REPLICA STATUS isn't known yet (before MySQL 8.0.22, MariaDB before 10.5.1);
        // 8.4 has no SLAVE, and a refused REPLICA STATUS would be refused again.
        let older = ignored.contains { $0.localizedCaseInsensitiveContains("syntax") }
        let followed = (replica?.isEmpty == false ? replica : older ? await rows("SHOW SLAVE STATUS", "SHOW SLAVE STATUS", &ignored) : nil)?.first ?? [:]
        if let source = followed["source_host"] ?? followed["master_host"] {
            replication = HealthShape.object([
                "role": "replica", "source": source,
                "io_running": followed["replica_io_running"] ?? followed["slave_io_running"],
                "sql_running": followed["replica_sql_running"] ?? followed["slave_sql_running"],
                "lag_s": HealthShape.round(followed["seconds_behind_source"] ?? followed["seconds_behind_master"]),
                "last_error": HealthShape.cut(followed["last_error"]),
                "last_io_error": HealthShape.cut(followed["last_io_error"]),
            ])
        } else if let size = HealthShape.number(status["wsrep_cluster_size"]), size > 0 {
            replication = HealthShape.object(["role": "galera", "cluster_size": Int(size), "cluster_status": status["wsrep_cluster_status"],
                                              "node_state": status["wsrep_local_state_comment"], "flow_control_paused": HealthShape.round(status["wsrep_flow_control_paused"])])
        } else {
            let replicas = await rows("SHOW REPLICAS", "SHOW REPLICAS", &ignored)
            replication = HealthShape.object(["role": replicas?.isEmpty == false ? "source" : "none", "replicas": replicas?.isEmpty == false ? replicas!.count : nil,
                                              "read_only": variables["read_only"]])
        }
        let requests = HealthShape.number(status["Innodb_buffer_pool_read_requests"]), reads = HealthShape.number(status["Innodb_buffer_pool_reads"])
        let byCommand = Dictionary(commands.map { ($0["state"] ?? "unknown", Int(HealthShape.number($0["n"]) ?? 0)) }, uniquingKeysWith: +)
        let connected = HealthShape.number(status["Threads_connected"])
        return HealthShape.object([
            "version": [variables["version"], variables["version_comment"]].compactMap { $0 }.joined(separator: " "),
            "uptime_s": HealthShape.round(status["Uptime"]),
            "database": sizes["db"],
            "database_bytes": HealthShape.round(sizes["db_bytes"]),
            "all_databases_bytes": HealthShape.round(sizes["all_bytes"]),
            "connections": HealthShape.object([
                "total": HealthShape.round(connected), "running": HealthShape.round(status["Threads_running"]), "max": HealthShape.round(variables["max_connections"]),
                "used_percent": HealthShape.percent(connected, of: HealthShape.number(variables["max_connections"])),
                "max_used": HealthShape.round(status["Max_used_connections"]), "by_command": byCommand.isEmpty ? nil : byCommand,
            ]),
            "running": running.isEmpty ? nil : running,
            "lock_waits": (waits ?? []).isEmpty ? nil : waits!.map { row in
                HealthShape.object(["waiting_s": HealthShape.round(row["waiting"]), "table": row["locked_table"], "waiting_id": row["waiting_pid"],
                                    "waiting_query": HealthShape.cut(row["waiting_query"]), "blocking_id": row["blocking_pid"], "blocking_query": HealthShape.cut(row["blocking_query"])])
            },
            "row_lock_waits_now": HealthShape.round(status["Innodb_row_lock_current_waits"]),
            "replication": replication,
            "cache_hit_percent": requests.flatMap { requests in reads.map { requests > 0 ? HealthShape.round((1 - $0 / requests) * 100) : nil } } ?? nil,
            "counters": HealthShape.object([
                "since": "the server's start",
                "deadlocks": HealthShape.round(deadlocks), "rollbacks": HealthShape.round(status["Com_rollback"]),
                "slow_queries": HealthShape.round(status["Slow_queries"]), "aborted_connects": HealthShape.round(status["Aborted_connects"]),
                "aborted_clients": HealthShape.round(status["Aborted_clients"]), "temp_disk_tables": HealthShape.round(status["Created_tmp_disk_tables"]),
                "statements": HealthShape.round(status["Questions"]),
            ]),
            "notes": notes.isEmpty ? nil : notes,
        ])
    }

    private func mysqlRunning(_ seconds: Double, _ notes: inout [String]) async -> [[String: Any]] {
        let rows = await rows("""
            SELECT ID AS id, TIME AS seconds, USER AS usr, DB AS db, COMMAND AS command, STATE AS state, LEFT(INFO, 1000) AS query
            FROM information_schema.PROCESSLIST
            WHERE COMMAND NOT IN ('Sleep', 'Daemon', 'Binlog Dump', 'Binlog Dump GTID') AND ID <> CONNECTION_ID() AND TIME >= \(Int(seconds.rounded(.up)))
            ORDER BY TIME DESC LIMIT 20
            """, "Running statements", &notes) ?? []
        return rows.map { row in
            Self.statement(row, keys: [("seconds", "running_s")], extra: ["id": row["id"], "user": row["usr"], "database": row["db"], "command": row["command"], "state": row["state"]])
        }
    }

    private func mysqlSlow(_ period: ToolPeriod, _ options: HealthShape.Options) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let since = Self.epoch(period.start), until = Self.epochUp(period.end)
        let order = ["total": "SUM_TIMER_WAIT", "mean": "AVG_TIMER_WAIT", "max": "MAX_TIMER_WAIT", "calls": "COUNT_STAR"][options.order] ?? "SUM_TIMER_WAIT"
        if let digests = await rows("""
            SELECT SCHEMA_NAME AS db, COUNT_STAR AS calls, SUM_TIMER_WAIT / 1e9 AS total_ms, AVG_TIMER_WAIT / 1e9 AS mean_ms, MAX_TIMER_WAIT / 1e9 AS max_ms,
                   SUM_ROWS_SENT AS rows_sent, SUM_ROWS_EXAMINED AS rows_examined, SUM_NO_INDEX_USED AS no_index, SUM_ERRORS AS errors,
                   UNIX_TIMESTAMP(FIRST_SEEN) AS first_seen, UNIX_TIMESTAMP(LAST_SEEN) AS last_seen, LEFT(DIGEST_TEXT, 1000) AS query
            FROM performance_schema.events_statements_summary_by_digest
            WHERE LAST_SEEN >= FROM_UNIXTIME(\(since)) AND FIRST_SEEN <= FROM_UNIXTIME(\(until)) AND MAX_TIMER_WAIT >= \(options.minMS) * 1e9
            ORDER BY \(order) DESC LIMIT \(options.limit + 1)
            """, "performance_schema's statement digests", &notes,
            hint: "It needs performance_schema = ON in my.cnf (a restart) and SELECT on performance_schema") {
            answer["cumulative"] = HealthShape.object([
                "source": "performance_schema.events_statements_summary_by_digest",
                "about": "Statements last run in the period; their counts and times are totals since first_seen.",
                "statements": HealthShape.capped(digests, options.limit, "statements", &notes).map { row in
                    Self.statement(row, keys: [("calls", "calls"), ("total_ms", "total_ms"), ("mean_ms", "mean_ms"), ("max_ms", "max_ms"), ("rows_sent", "rows_sent"),
                                               ("rows_examined", "rows_examined"), ("no_index", "without_index"), ("errors", "errors")],
                                   extra: ["database": row["db"], "first_seen": HealthShape.time(row["first_seen"]), "last_seen": HealthShape.time(row["last_seen"])])
                },
            ])
        }
        // The period's own statements: the slow log when it is kept in a table, else performance_schema's history.
        let logging = Self.pairs(await optional("SHOW GLOBAL VARIABLES WHERE Variable_name IN ('slow_query_log', 'log_output', 'long_query_time')"),
                                 "variable_name", "value")
        var timed: [Row]?
        var source = ""
        if logging["slow_query_log"] == "ON", logging["log_output"]?.uppercased().contains("TABLE") == true {
            source = "mysql.slow_log (long_query_time = \(logging["long_query_time"] ?? "?") s)"
            timed = await rows("""
                SELECT UNIX_TIMESTAMP(start_time) AS seen_at, TIME_TO_SEC(query_time) * 1000 AS ms, db, rows_sent, rows_examined,
                       LEFT(CONVERT(sql_text USING utf8mb4), 1000) AS query
                FROM mysql.slow_log
                WHERE start_time >= FROM_UNIXTIME(\(since)) AND start_time <= FROM_UNIXTIME(\(until)) AND TIME_TO_SEC(query_time) * 1000 >= \(options.minMS)
                ORDER BY query_time DESC LIMIT 1000
                """, "mysql.slow_log", &notes)
        } else {
            source = "performance_schema.events_statements_history_long (times approximate)"
            var ignored: [String] = []
            timed = await rows("""
                SELECT UNIX_TIMESTAMP() - (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Uptime') + h.TIMER_START / 1e12 AS seen_at,
                       h.TIMER_WAIT / 1e9 AS ms, h.CURRENT_SCHEMA AS db, h.ROWS_SENT AS rows_sent, h.ROWS_EXAMINED AS rows_examined, LEFT(h.SQL_TEXT, 1000) AS query
                FROM performance_schema.events_statements_history_long h
                WHERE h.TIMER_WAIT >= \(options.minMS) * 1e9 AND h.SQL_TEXT IS NOT NULL
                HAVING seen_at >= \(since) AND seen_at <= \(until)
                ORDER BY ms DESC LIMIT 1000
                """, "history", &ignored)
            if timed?.isEmpty != false {
                timed = nil
                notes.append("No statement of the period's own: the slow log isn't kept in a table (SET GLOBAL slow_query_log = ON, log_output = 'TABLE') "
                             + "and events_statements_history_long is empty or off (UPDATE performance_schema.setup_consumers SET ENABLED = 'YES' WHERE NAME = 'events_statements_history_long').")
            }
        }
        if let timed {
            let items = timed.compactMap { row -> (key: String, at: Date, ms: Double, example: String)? in
                guard let at = HealthShape.number(row["seen_at"]), let ms = HealthShape.number(row["ms"]), let text = row["query"] else { return nil }
                return (HealthShape.normalized(text), Date(timeIntervalSince1970: at), ms, text)
            }
            answer["in_period"] = HealthShape.object(["source": source,
                                                      "statements": HealthShape.capped(Self.groups(items, order: options.order), options.limit, "statements", &notes)])
        }
        let running = await mysqlRunning(options.minMS / 1000, &notes)
        if !running.isEmpty { answer["running_now"] = running }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    private func mysqlErrors(_ period: ToolPeriod, limit: Int, warnings: Bool) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let since = Self.epoch(period.start), until = Self.epochUp(period.end)
        // MySQL 8.0.22 and later keep the error log in a table.
        var ignored: [String] = []
        if let logged = await rows("""
            SELECT UNIX_TIMESTAMP(LOGGED) AS seen_at, PRIO AS prio, ERROR_CODE AS code, SUBSYSTEM AS subsystem, LEFT(DATA, 1000) AS message
            FROM performance_schema.error_log
            WHERE LOGGED >= FROM_UNIXTIME(\(since)) AND LOGGED <= FROM_UNIXTIME(\(until)) AND PRIO IN (\(warnings ? "'Error', 'Warning'" : "'Error'"))
            ORDER BY LOGGED DESC LIMIT 2000
            """, "error_log", &ignored) {
            var groups: [String: (prio: String, code: String, subsystem: String?, count: Int, first: Double, last: Double, message: String)] = [:]
            for row in logged {
                guard let at = HealthShape.number(row["seen_at"]) else { continue }
                let message = row["message"] ?? ""
                let key = (row["code"] ?? "") + "|" + HealthShape.normalized(message)
                if var group = groups[key] {
                    group.count += 1
                    group.first = min(group.first, at)
                    group.last = max(group.last, at)
                    groups[key] = group
                } else {
                    groups[key] = (row["prio"] ?? "", row["code"] ?? "", row["subsystem"], 1, at, at, message)
                }
            }
            let sorted = groups.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.last > $1.last }
            answer["log"] = HealthShape.object([
                "source": "performance_schema.error_log",
                "entries": HealthShape.capped(sorted, limit, "kinds of log entries", &notes).map { group in
                    HealthShape.object(["level": group.prio, "code": group.code, "subsystem": group.subsystem, "count": group.count,
                                        "first": HealthShape.time(group.first), "last": HealthShape.time(group.last), "message": HealthShape.cut(group.message)])
                },
            ])
        } else if let why = ignored.first, why.localizedCaseInsensitiveContains("denied") {
            // The table is there but the user may not read it: say so, not that the version lacks it.
            notes.append(why + ". It needs SELECT on performance_schema (GRANT SELECT ON performance_schema.* TO the user)")
        } else {
            notes.append("The server's error log isn't readable as a table here (performance_schema.error_log is MySQL 8.0.22's and later's); it is in the file log_error names.")
        }
        if let raised = await rows("""
            SELECT ERROR_NUMBER AS code, ERROR_NAME AS name, SQL_STATE AS sql_state, SUM_ERROR_RAISED AS raised, SUM_ERROR_HANDLED AS handled,
                   UNIX_TIMESTAMP(FIRST_SEEN) AS first_seen, UNIX_TIMESTAMP(LAST_SEEN) AS last_seen
            FROM performance_schema.events_errors_summary_global_by_error
            WHERE SUM_ERROR_RAISED > 0 AND LAST_SEEN >= FROM_UNIXTIME(\(since))
            ORDER BY SUM_ERROR_RAISED DESC LIMIT \(limit + 1)
            """, "events_errors_summary_global_by_error", &ignored) {
            answer["by_error"] = HealthShape.object([
                "source": "performance_schema.events_errors_summary_global_by_error",
                "about": "Errors last raised in the period; counts are totals since first_seen.",
                "errors": HealthShape.capped(raised, limit, "errors", &notes).map { row in
                    HealthShape.object(["code": row["code"], "name": row["name"], "sqlstate": row["sql_state"], "raised": HealthShape.round(row["raised"]),
                                        "handled": HealthShape.round(row["handled"]), "first_seen": HealthShape.time(row["first_seen"]),
                                        "last_seen": HealthShape.time(row["last_seen"])])
                },
            ])
        }
        if let failing = await rows("""
            SELECT UNIX_TIMESTAMP() - (SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME = 'Uptime') + h.TIMER_START / 1e12 AS seen_at,
                   h.MYSQL_ERRNO AS code, h.RETURNED_SQLSTATE AS sql_state, LEFT(h.MESSAGE_TEXT, 500) AS message, h.CURRENT_SCHEMA AS db, LEFT(h.SQL_TEXT, 1000) AS query
            FROM performance_schema.events_statements_history_long h
            WHERE h.ERRORS > 0 AND h.THREAD_ID <> (SELECT THREAD_ID FROM performance_schema.threads WHERE PROCESSLIST_ID = CONNECTION_ID())
            HAVING seen_at >= \(since) AND seen_at <= \(until)
            ORDER BY seen_at DESC LIMIT \(limit + 1)
            """, "history", &ignored), !failing.isEmpty {
            answer["failed_statements"] = HealthShape.capped(failing, limit, "failed statements", &notes).map { row in
                Self.statement(row, keys: [], extra: ["at": HealthShape.time(row["seen_at"]), "code": row["code"], "sqlstate": row["sql_state"],
                                                      "message": HealthShape.cut(row["message"]), "database": row["db"]])
            }
        }
        if let digests = await rows("""
            SELECT SUM_ERRORS AS errors, COUNT_STAR AS calls, SCHEMA_NAME AS db, UNIX_TIMESTAMP(LAST_SEEN) AS last_seen, LEFT(DIGEST_TEXT, 1000) AS query
            FROM performance_schema.events_statements_summary_by_digest
            WHERE SUM_ERRORS > 0 AND LAST_SEEN >= FROM_UNIXTIME(\(since)) AND FIRST_SEEN <= FROM_UNIXTIME(\(until))
              AND DIGEST_TEXT NOT LIKE 'SHOW %' AND DIGEST_TEXT NOT LIKE '%`performance_schema` .%'
              AND DIGEST_TEXT NOT LIKE '%`information_schema` .%' AND DIGEST_TEXT NOT LIKE '%`sys` .%'
            ORDER BY SUM_ERRORS DESC LIMIT \(limit + 1)
            """, "performance_schema's statement digests", &notes, hint: "It needs performance_schema = ON in my.cnf (a restart)"), !digests.isEmpty {
            answer["statements_with_errors"] = HealthShape.capped(digests, limit, "statements", &notes).map { row in
                Self.statement(row, keys: [("errors", "errors"), ("calls", "calls")], extra: ["database": row["db"], "last_seen": HealthShape.time(row["last_seen"])])
            }
        }
        let status = Self.pairs(await rows("SHOW GLOBAL STATUS WHERE Variable_name LIKE 'Aborted%' OR Variable_name LIKE 'Connection_errors%'",
                                           "SHOW GLOBAL STATUS", &notes), "variable_name", "value")
        answer["counters"] = (["since": "the server's start"] as [String: Any]).merging(status.compactMapValues { HealthShape.round($0) }.filter { ($0.value as? Int64) != 0 }) { $1 }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    // MARK: SQL Server

    /// The server's local time `date` is, as SQL: its DMVs keep local times.
    static func sqlServerLocal(_ date: Date) -> String {
        "DATEADD(minute, -DATEDIFF(minute, SYSDATETIME(), SYSUTCDATETIME()), DATEADD(second, \(epoch(date)), '19700101'))"
    }

    /// A local time of the server as seconds since 1970.
    static func sqlServerEpoch(_ local: String) -> String {
        "DATEDIFF(second, '19700101', DATEADD(minute, DATEDIFF(minute, SYSDATETIME(), SYSUTCDATETIME()), \(local)))"
    }

    private func sqlServerStatus(_ minSeconds: Double) async -> [String: Any] {
        var notes: [String] = []
        let rights = "It needs VIEW SERVER STATE (GRANT VIEW SERVER STATE TO the login)"
        let server = await rows("""
            SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64)) AS version, CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
                   DATEDIFF(second, i.sqlserver_start_time, SYSDATETIME()) AS uptime, DB_NAME() AS db,
                   (SELECT SUM(CAST(size AS bigint)) * 8192 FROM sys.database_files) AS bytes, @@MAX_CONNECTIONS AS max
            FROM sys.dm_os_sys_info i
            """, "The server's version", &notes, hint: rights)?.first ?? [:]
        let states = await rows("SELECT status AS state, COUNT(*) AS n FROM sys.dm_exec_sessions WHERE is_user_process = 1 GROUP BY status",
                                "sys.dm_exec_sessions", &notes) ?? []
        let running = await sqlServerRunning(minSeconds, &notes)
        let blocked = await rows("""
            SELECT TOP 20 r.session_id AS id, r.blocking_session_id AS blocker, r.wait_type AS wait, r.wait_time / 1000.0 AS waiting, LEFT(t.text, 1000) AS query
            FROM sys.dm_exec_requests r OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
            WHERE r.blocking_session_id <> 0 ORDER BY r.wait_time DESC
            """, "Blocked requests", &notes) ?? []
        let waits = await rows("""
            SELECT TOP 10 wait_type AS wait, wait_time_ms AS ms, waiting_tasks_count AS tasks FROM sys.dm_os_wait_stats
            WHERE wait_time_ms > 0 AND wait_type NOT LIKE 'SLEEP%' AND wait_type NOT LIKE 'BROKER%' AND wait_type NOT LIKE 'XE%' AND wait_type NOT LIKE 'SQLTRACE%'
              AND wait_type NOT LIKE 'CLR%' AND wait_type NOT LIKE 'HADR_FILESTREAM%' AND wait_type NOT LIKE 'QDS%' AND wait_type NOT LIKE 'PREEMPTIVE_XE%'
              AND wait_type NOT IN ('LAZYWRITER_SLEEP', 'CHECKPOINT_QUEUE', 'REQUEST_FOR_DEADLOCK_SEARCH', 'LOGMGR_QUEUE', 'DIRTY_PAGE_POLL', 'WAITFOR',
                                    'SP_SERVER_DIAGNOSTICS_SLEEP', 'ONDEMAND_TASK_QUEUE', 'FT_IFTS_SCHEDULER_IDLE_WAIT', 'KSOURCE_WAKEUP', 'RESOURCE_QUEUE',
                                    'SOS_WORK_DISPATCHER', 'PWAIT_EXTENSIBILITY_CLEANUP_TASK', 'HADR_WORK_QUEUE', 'HADR_CLUSAPI_CALL', 'HADR_TIMER_TASK',
                                    'HADR_NOTIFICATION_DEQUEUE', 'HADR_LOGCAPTURE_WAIT', 'PARALLEL_REDO_WORKER_WAIT_WORK', 'PARALLEL_REDO_DRAIN_WORKER')
            ORDER BY wait_time_ms DESC
            """, "sys.dm_os_wait_stats", &notes) ?? []
        let counters = Self.pairs(await rows("""
            SELECT RTRIM(counter_name) AS name, cntr_value AS value FROM sys.dm_os_performance_counters
            WHERE (counter_name IN ('Buffer cache hit ratio', 'Buffer cache hit ratio base', 'Page life expectancy') AND object_name LIKE '%Buffer Manager%')
               OR (counter_name IN ('Number of Deadlocks/sec', 'Lock Waits/sec') AND instance_name = '_Total')
               OR counter_name IN ('User Connections', 'Processes blocked')
            """, "sys.dm_os_performance_counters", &notes), "name", "value")
        var ignored: [String] = []
        let groups = await rows("""
            SELECT ag.name AS ag, ar.replica_server_name AS replica, ars.role_desc AS role, ars.synchronization_health_desc AS health,
                   ars.connected_state_desc AS connected, ars.is_local AS here,
                   (SELECT SUM(drs.log_send_queue_size) FROM sys.dm_hadr_database_replica_states drs WHERE drs.replica_id = ar.replica_id) AS send_kb,
                   (SELECT SUM(drs.redo_queue_size) FROM sys.dm_hadr_database_replica_states drs WHERE drs.replica_id = ar.replica_id) AS redo_kb
            FROM sys.availability_groups ag
            JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
            LEFT JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id
            """, "Availability groups", &ignored) ?? []
        let byState = Dictionary(states.map { ($0["state"] ?? "unknown", Int(HealthShape.number($0["n"]) ?? 0)) }, uniquingKeysWith: +)
        let total = HealthShape.number(counters["User Connections"]) ?? Double(byState.values.reduce(0, +))
        return HealthShape.object([
            "version": [server["version"], server["edition"]].compactMap { $0 }.joined(separator: " "),
            "uptime_s": HealthShape.round(server["uptime"]),
            "database": server["db"],
            "database_bytes": HealthShape.round(server["bytes"]),
            "connections": HealthShape.object(["total": HealthShape.round(total), "max": HealthShape.round(server["max"]),
                                               "used_percent": HealthShape.percent(total, of: HealthShape.number(server["max"])),
                                               "user_sessions_by_status": byState.isEmpty ? nil : byState]),
            "running": running.isEmpty ? nil : running,
            "blocked": blocked.isEmpty ? nil : blocked.map { row in
                Self.statement(row, keys: [("waiting", "waiting_s")], extra: ["session": row["id"], "blocked_by": row["blocker"], "wait": row["wait"]])
            },
            "processes_blocked": HealthShape.round(counters["Processes blocked"]),
            "top_waits": waits.isEmpty ? nil : waits.map { HealthShape.object(["wait": $0["wait"], "ms": HealthShape.round($0["ms"]), "tasks": HealthShape.round($0["tasks"])]) },
            "replication": groups.isEmpty ? ["role": "none: no availability group"] as [String: Any] : [
                "availability_groups": groups.map { row in
                    HealthShape.object(["group": row["ag"], "replica": row["replica"], "role": row["role"], "health": row["health"], "connected": row["connected"],
                                        "this_server": row["here"] == "1" || row["here"] == "true" ? true : nil,
                                        "send_queue_kb": HealthShape.round(row["send_kb"]), "redo_queue_kb": HealthShape.round(row["redo_kb"])])
                },
            ],
            "cache_hit_percent": HealthShape.percent(HealthShape.number(counters["Buffer cache hit ratio"]), of: HealthShape.number(counters["Buffer cache hit ratio base"])),
            "page_life_expectancy_s": HealthShape.round(counters["Page life expectancy"]),
            "counters": HealthShape.object(["since": "the server's start", "deadlocks": HealthShape.round(counters["Number of Deadlocks/sec"]),
                                            "lock_waits": HealthShape.round(counters["Lock Waits/sec"])]),
            "notes": notes.isEmpty ? nil : notes,
        ])
    }

    private func sqlServerRunning(_ seconds: Double, _ notes: inout [String]) async -> [[String: Any]] {
        let rows = await rows("""
            SELECT TOP 20 r.session_id AS id, r.total_elapsed_time / 1000.0 AS seconds, r.status AS state, s.login_name AS login, DB_NAME(r.database_id) AS db,
                   r.wait_type AS wait, NULLIF(r.blocking_session_id, 0) AS blocker, LEFT(t.text, 1000) AS query
            FROM sys.dm_exec_requests r
            JOIN sys.dm_exec_sessions s ON r.session_id = s.session_id
            OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
            WHERE s.is_user_process = 1 AND r.session_id <> @@SPID AND r.total_elapsed_time >= \(Int(seconds * 1000))
            ORDER BY r.total_elapsed_time DESC
            """, "Running requests", &notes, hint: "It needs VIEW SERVER STATE") ?? []
        return rows.map { row in
            Self.statement(row, keys: [("seconds", "running_s")], extra: ["session": row["id"], "login": row["login"], "database": row["db"], "state": row["state"],
                                                                         "wait": row["wait"], "blocked_by": row["blocker"]])
        }
    }

    private func sqlServerSlow(_ period: ToolPeriod, _ options: HealthShape.Options) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let order = ["total": "total_ms", "mean": "mean_ms", "max": "max_ms", "calls": "calls"][options.order] ?? "total_ms"
        if let cached = await rows("""
            WITH q AS (
                SELECT qs.query_hash, qs.execution_count, qs.total_elapsed_time, qs.max_elapsed_time, qs.total_rows, qs.total_logical_reads,
                       qs.creation_time, qs.last_execution_time, DB_NAME(t.dbid) AS db,
                       SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                                 (CASE WHEN qs.statement_end_offset = -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1) AS statement
                FROM sys.dm_exec_query_stats qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) t
                WHERE qs.last_execution_time >= \(Self.sqlServerLocal(period.start)) AND qs.last_execution_time <= \(Self.sqlServerLocal(period.end))
                  AND qs.max_elapsed_time >= \(Int(options.minMS * 1000))
            )
            SELECT TOP (\(options.limit + 1)) SUM(execution_count) AS calls, SUM(total_elapsed_time) / 1000.0 AS total_ms,
                   SUM(total_elapsed_time) / 1000.0 / NULLIF(SUM(execution_count), 0) AS mean_ms, MAX(max_elapsed_time) / 1000.0 AS max_ms,
                   SUM(total_rows) AS rows_returned, SUM(total_logical_reads) AS logical_reads, MIN(db) AS db,
                   \(Self.sqlServerEpoch("MIN(creation_time)")) AS cached, \(Self.sqlServerEpoch("MAX(last_execution_time)")) AS last_run,
                   LEFT(MIN(statement), 1000) AS query
            FROM q GROUP BY query_hash ORDER BY \(order) DESC
            """, "sys.dm_exec_query_stats", &notes, hint: "It needs VIEW SERVER STATE") {
            answer["cumulative"] = HealthShape.object([
                "source": "sys.dm_exec_query_stats (the plan cache)",
                "about": "Statements last run in the period; counts and times are totals since their plan was cached.",
                "statements": HealthShape.capped(cached, options.limit, "statements", &notes).map { row in
                    Self.statement(row, keys: [("calls", "calls"), ("total_ms", "total_ms"), ("mean_ms", "mean_ms"), ("max_ms", "max_ms"),
                                               ("rows_returned", "rows"), ("logical_reads", "logical_reads")],
                                   extra: ["database": row["db"], "cached": HealthShape.time(row["cached"]), "last_run": HealthShape.time(row["last_run"])])
                },
            ])
        }
        // Query Store keeps times per interval: the period's own, in this database, where it is on.
        let store = await optional("SELECT actual_state_desc AS state FROM sys.database_query_store_options")?.first?["state"]
        if let store, store != "OFF" {
            let start = ISO8601DateFormatter().string(from: period.start), end = ISO8601DateFormatter().string(from: period.end)
            if let stored = await rows("""
                SELECT TOP (\(options.limit + 1)) q.query_id AS id, SUM(rs.count_executions) AS calls, SUM(rs.avg_duration * rs.count_executions) / 1000.0 AS total_ms,
                       SUM(rs.avg_duration * rs.count_executions) / 1000.0 / NULLIF(SUM(rs.count_executions), 0) AS mean_ms, MAX(rs.max_duration) / 1000.0 AS max_ms,
                       SUM(rs.avg_rowcount * rs.count_executions) AS rows_returned, LEFT(MIN(qt.query_sql_text), 1000) AS query,
                       DATEDIFF(second, '19700101', CONVERT(datetime2, SWITCHOFFSET(MAX(rs.last_execution_time), '+00:00'))) AS last_run
                FROM sys.query_store_runtime_stats rs
                JOIN sys.query_store_runtime_stats_interval i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
                JOIN sys.query_store_plan p ON p.plan_id = rs.plan_id
                JOIN sys.query_store_query q ON q.query_id = p.query_id
                JOIN sys.query_store_query_text qt ON qt.query_text_id = q.query_text_id
                WHERE i.end_time > CAST('\(start)' AS datetimeoffset) AND i.start_time < CAST('\(end)' AS datetimeoffset) AND rs.max_duration >= \(Int(options.minMS * 1000))
                GROUP BY q.query_id ORDER BY \(order) DESC
                """, "Query Store", &notes) {
                answer["in_period"] = HealthShape.object([
                    "source": "Query Store of this database (its intervals overlapping the period)",
                    "statements": HealthShape.capped(stored, options.limit, "statements", &notes).map { row in
                        Self.statement(row, keys: [("calls", "calls"), ("total_ms", "total_ms"), ("mean_ms", "mean_ms"), ("max_ms", "max_ms"), ("rows_returned", "rows")],
                                       extra: ["query_id": row["id"], "last_run": HealthShape.time(row["last_run"])])
                    },
                ])
            }
        } else if store == "OFF" {
            notes.append("Query Store is off in this database, so there are no times per period: ALTER DATABASE CURRENT SET QUERY_STORE = ON.")
        }
        let running = await sqlServerRunning(options.minMS / 1000, &notes)
        if !running.isEmpty { answer["running_now"] = running }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    private func sqlServerErrors(_ period: ToolPeriod, limit: Int) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let since = Self.epoch(period.start), until = Self.epochUp(period.end)
        // The exceptions ring buffer: the server's last few hundred errors, their time counted from its start.
        if let exceptions = await rows("""
            WITH rb AS (
                SELECT DATEADD(second, -CAST((i.ms_ticks - r.timestamp) / 1000 AS int), SYSUTCDATETIME()) AS at_utc, CAST(r.record AS xml) AS x
                FROM sys.dm_os_ring_buffers r CROSS JOIN sys.dm_os_sys_info i
                WHERE r.ring_buffer_type = 'RING_BUFFER_EXCEPTION'
            ), e AS (
                SELECT at_utc, x.value('(Record/Exception/Error)[1]', 'int') AS code, x.value('(Record/Exception/Severity)[1]', 'int') AS severity FROM rb
            )
            SELECT TOP (\(limit + 1)) e.code, MAX(e.severity) AS severity, COUNT(*) AS n,
                   DATEDIFF(second, '19700101', MIN(e.at_utc)) AS first_at, DATEDIFF(second, '19700101', MAX(e.at_utc)) AS last_at, MAX(m.text) AS message
            FROM e LEFT JOIN sys.messages m ON m.message_id = e.code AND m.language_id = 1033
            WHERE e.at_utc >= DATEADD(second, \(since), '19700101') AND e.at_utc <= DATEADD(second, \(until), '19700101')
            GROUP BY e.code ORDER BY n DESC
            """, "sys.dm_os_ring_buffers", &notes, hint: "It needs VIEW SERVER STATE") {
            answer["exceptions"] = HealthShape.object([
                "source": "sys.dm_os_ring_buffers RING_BUFFER_EXCEPTION (the server's last few hundred errors)",
                "errors": HealthShape.capped(exceptions, limit, "errors", &notes).map { row in
                    HealthShape.object(["code": row["code"], "severity": row["severity"], "count": HealthShape.round(row["n"]),
                                        "first": HealthShape.time(row["first_at"]), "last": HealthShape.time(row["last_at"]), "message": HealthShape.cut(row["message"])])
                },
            ])
        }
        // system_health keeps severe errors and deadlocks with their times (timestamp_utc: SQL Server 2017 and later).
        var ignored: [String] = []
        if let events = await rows("""
            WITH f AS (
                SELECT object_name AS event, CAST(timestamp_utc AS datetime2) AS at_utc, CAST(event_data AS xml) AS x
                FROM sys.fn_xe_file_target_read_file('system_health*.xel', NULL, NULL, NULL)
                WHERE object_name IN ('error_reported', 'xml_deadlock_report')
                  AND CAST(timestamp_utc AS datetime2) >= DATEADD(second, \(since), '19700101') AND CAST(timestamp_utc AS datetime2) <= DATEADD(second, \(until), '19700101')
            )
            SELECT TOP 500 event, DATEDIFF(second, '19700101', at_utc) AS at, x.value('(event/data[@name="error_number"]/value)[1]', 'int') AS code,
                   x.value('(event/data[@name="severity"]/value)[1]', 'int') AS severity, LEFT(x.value('(event/data[@name="message"]/value)[1]', 'nvarchar(max)'), 1000) AS message
            FROM f ORDER BY at_utc DESC
            """, "system_health", &ignored) {
            let deadlocks = events.filter { $0["event"] == "xml_deadlock_report" }
            var groups: [String: (code: String?, severity: String?, count: Int, first: Double, last: Double, message: String)] = [:]
            for row in events where row["event"] == "error_reported" {
                guard let at = HealthShape.number(row["at"]) else { continue }
                let key = (row["code"] ?? "") + "|" + HealthShape.normalized(row["message"] ?? "")
                if var group = groups[key] {
                    group.count += 1
                    group.first = min(group.first, at)
                    group.last = max(group.last, at)
                    groups[key] = group
                } else {
                    groups[key] = (row["code"], row["severity"], 1, at, at, row["message"] ?? "")
                }
            }
            answer["system_health"] = HealthShape.object([
                "source": "the system_health session's files (severe errors and deadlocks)",
                "deadlocks": deadlocks.count,
                "last_deadlock": HealthShape.time(deadlocks.first?["at"]),
                "errors": groups.values.sorted { $0.count > $1.count }.prefix(limit).map { group in
                    HealthShape.object(["code": group.code, "severity": group.severity, "count": group.count, "first": HealthShape.time(group.first),
                                        "last": HealthShape.time(group.last), "message": HealthShape.cut(group.message)])
                },
            ])
        } else {
            notes.append("The system_health session's files weren't read (they need VIEW SERVER STATE, and timestamp_utc SQL Server 2017). "
                         + "The error log itself is read by sp_readerrorlog, which the read-only path doesn't run.")
        }
        let counters = await rows("""
            SELECT RTRIM(instance_name) AS kind, cntr_value AS n FROM sys.dm_os_performance_counters WHERE object_name LIKE '%SQL Errors%' AND counter_name = 'Errors/sec'
            """, "sys.dm_os_performance_counters", &notes) ?? []
        var totals: [String: Any] = ["since": "the server's start"]
        for row in counters { if let kind = row["kind"], let value = HealthShape.round(row["n"]) { totals[kind] = value } }
        answer["counters"] = totals
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }

    // MARK: ClickHouse

    /// query_log's rows of the period: its day first, which is how the table is sorted.
    static func clickHousePeriod(_ period: ToolPeriod) -> String {
        let since = epoch(period.start), until = epochUp(period.end)
        return "event_date >= toDate(toDateTime(\(since))) AND event_date <= toDate(toDateTime(\(until))) "
            + "AND event_time >= toDateTime(\(since)) AND event_time <= toDateTime(\(until))"
    }

    private func clickHouseStatus(_ minSeconds: Double) async -> [String: Any] {
        var notes: [String] = []
        let server = await rows("""
            SELECT version() AS version, uptime() AS uptime, currentDatabase() AS db,
                   (SELECT sum(bytes_on_disk) FROM system.parts WHERE active AND database = currentDatabase()) AS bytes,
                   (SELECT sum(bytes_on_disk) FROM system.parts WHERE active) AS all_bytes
            """, "The server's version", &notes)?.first ?? [:]
        let metrics = Self.pairs(await rows("""
            SELECT metric, toString(value) AS value FROM system.metrics
            WHERE metric IN ('Query', 'TCPConnection', 'HTTPConnection', 'MySQLConnection', 'PostgreSQLConnection', 'InterserverConnection', 'MemoryTracking',
                             'Merge', 'PartMutation', 'ReadonlyReplica', 'DelayedInserts')
            """, "system.metrics", &notes), "metric", "value")
        let asynchronous = Self.pairs(await rows("""
            SELECT metric, toString(value) AS value FROM system.asynchronous_metrics
            WHERE metric IN ('OSMemoryTotal', 'MaxPartCountForPartition', 'ReplicasMaxAbsoluteDelay', 'ReplicasMaxQueueSize', 'LoadAverage1')
            """, "system.asynchronous_metrics", &notes), "metric", "value")
        let events = Self.pairs(await rows("""
            SELECT event, toString(value) AS value FROM system.events
            WHERE event IN ('Query', 'FailedQuery', 'FailedSelectQuery', 'FailedInsertQuery', 'MarkCacheHits', 'MarkCacheMisses', 'RejectedInserts', 'DelayedInserts')
            """, "system.events", &notes), "event", "value")
        let maxConnections = await optional("SELECT value FROM system.server_settings WHERE name = 'max_connections'")?.first?["value"]
        let running = await clickHouseRunning(minSeconds, &notes)
        let merges = await rows("""
            SELECT database || '.' || table AS tbl, elapsed, progress, num_parts, total_size_bytes_compressed AS bytes, is_mutation
            FROM system.merges ORDER BY elapsed DESC LIMIT 10
            """, "system.merges", &notes) ?? []
        let replicated = await rows("SELECT count() AS n FROM system.replicas", "system.replicas", &notes)?.first?["n"]
        let lagging = await rows("""
            SELECT database || '.' || table AS tbl, is_readonly, is_session_expired, absolute_delay, queue_size, active_replicas, total_replicas
            FROM system.replicas
            WHERE is_readonly OR is_session_expired OR absolute_delay > 0 OR queue_size > 20 OR active_replicas < total_replicas
            ORDER BY absolute_delay DESC LIMIT 20
            """, "system.replicas", &notes) ?? []
        let connections = ["TCPConnection", "HTTPConnection", "MySQLConnection", "PostgreSQLConnection"].compactMap { HealthShape.number(metrics[$0]) }.reduce(0, +)
        let hits = HealthShape.number(events["MarkCacheHits"]), misses = HealthShape.number(events["MarkCacheMisses"])
        return HealthShape.object([
            "version": server["version"],
            "uptime_s": HealthShape.round(server["uptime"]),
            "database": server["db"],
            "database_bytes": HealthShape.round(server["bytes"]),
            "all_databases_bytes": HealthShape.round(server["all_bytes"]),
            "connections": HealthShape.object(["total": HealthShape.round(connections), "max": HealthShape.round(maxConnections),
                                               "used_percent": HealthShape.percent(connections, of: HealthShape.number(maxConnections)),
                                               "queries_running": HealthShape.round(metrics["Query"]),
                                               "by_protocol": HealthShape.object(["tcp": HealthShape.round(metrics["TCPConnection"]), "http": HealthShape.round(metrics["HTTPConnection"]),
                                                                                  "interserver": HealthShape.round(metrics["InterserverConnection"])])]),
            "memory_bytes": HealthShape.round(metrics["MemoryTracking"]),
            "memory_percent": HealthShape.percent(HealthShape.number(metrics["MemoryTracking"]), of: HealthShape.number(asynchronous["OSMemoryTotal"])),
            "load_average_1m": HealthShape.round(asynchronous["LoadAverage1"]),
            "running": running.isEmpty ? nil : running,
            "merges": HealthShape.object([
                "running": HealthShape.round(metrics["Merge"]), "mutations": HealthShape.round(metrics["PartMutation"]),
                "max_parts_in_partition": HealthShape.round(asynchronous["MaxPartCountForPartition"]),
                "longest": merges.isEmpty ? nil : merges.map { row in
                    HealthShape.object(["table": row["tbl"], "elapsed_s": HealthShape.round(row["elapsed"]), "progress_percent": HealthShape.round((HealthShape.number(row["progress"]) ?? 0) * 100),
                                        "parts": HealthShape.round(row["num_parts"]), "bytes": HealthShape.round(row["bytes"]), "mutation": row["is_mutation"] == "1" ? true : nil])
                },
            ]),
            "replication": HealthShape.object([
                "replicated_tables": HealthShape.round(replicated), "readonly_replicas": HealthShape.round(metrics["ReadonlyReplica"]),
                "max_delay_s": HealthShape.round(asynchronous["ReplicasMaxAbsoluteDelay"]), "max_queue": HealthShape.round(asynchronous["ReplicasMaxQueueSize"]),
                "problems": lagging.isEmpty ? nil : lagging.map { row in
                    HealthShape.object(["table": row["tbl"], "readonly": row["is_readonly"] == "1" ? true : nil, "session_expired": row["is_session_expired"] == "1" ? true : nil,
                                        "delay_s": HealthShape.round(row["absolute_delay"]), "queue": HealthShape.round(row["queue_size"]),
                                        "replicas": "\(row["active_replicas"] ?? "?") of \(row["total_replicas"] ?? "?") active"])
                },
            ]),
            "cache_hit_percent": HealthShape.percent(hits, of: (hits ?? 0) + (misses ?? 0)),
            "counters": HealthShape.object(["since": "the server's start", "queries": HealthShape.round(events["Query"]), "failed": HealthShape.round(events["FailedQuery"]),
                                            "rejected_inserts": HealthShape.round(events["RejectedInserts"]), "delayed_inserts": HealthShape.round(events["DelayedInserts"])]),
            "notes": notes.isEmpty ? nil : notes,
        ])
    }

    private func clickHouseRunning(_ seconds: Double, _ notes: inout [String]) async -> [[String: Any]] {
        let rows = await rows("""
            SELECT query_id, user, elapsed, read_rows, memory_usage, left(query, 1000) AS query
            FROM system.processes WHERE elapsed >= \(seconds) AND query_id != queryID() ORDER BY elapsed DESC LIMIT 20
            """, "system.processes", &notes) ?? []
        return rows.map { row in
            Self.statement(row, keys: [("elapsed", "running_s"), ("read_rows", "rows_read"), ("memory_usage", "memory_bytes")],
                           extra: ["query_id": row["query_id"], "user": row["user"]])
        }
    }

    private func clickHouseSlow(_ period: ToolPeriod, _ options: HealthShape.Options) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        let order = ["total": "total_ms", "mean": "mean_ms", "max": "max_ms", "calls": "calls"][options.order] ?? "total_ms"
        if let statements = await rows("""
            SELECT count() AS calls, sum(query_duration_ms) AS total_ms, avg(query_duration_ms) AS mean_ms, quantile(0.95)(query_duration_ms) AS p95_ms,
                   max(query_duration_ms) AS max_ms, sum(read_rows) AS rows_read, sum(read_bytes) AS bytes_read, max(memory_usage) AS max_memory,
                   any(user) AS any_user, toUnixTimestamp(min(event_time)) AS first_at, toUnixTimestamp(max(event_time)) AS last_at, left(any(query), 1000) AS example
            FROM system.query_log
            WHERE \(Self.clickHousePeriod(period)) AND type = 'QueryFinish' AND query_duration_ms >= \(options.minMS)
            GROUP BY normalized_query_hash ORDER BY \(order) DESC LIMIT \(options.limit + 1)
            """, "system.query_log", &notes, hint: "It needs log_queries = 1 (the default) and SELECT on system.query_log") {
            answer["in_period"] = HealthShape.object([
                "source": "system.query_log of this server, grouped by normalized_query_hash",
                "statements": HealthShape.capped(statements, options.limit, "statements", &notes).map { row in
                    Self.statement(row, keys: [("calls", "calls"), ("total_ms", "total_ms"), ("mean_ms", "mean_ms"), ("p95_ms", "p95_ms"), ("max_ms", "max_ms"),
                                               ("rows_read", "rows_read"), ("bytes_read", "bytes_read"), ("max_memory", "max_memory_bytes")], query: "example",
                                   extra: ["user": row["any_user"], "first": HealthShape.time(row["first_at"]), "last": HealthShape.time(row["last_at"])])
                },
            ])
        }
        let running = await clickHouseRunning(options.minMS / 1000, &notes)
        if !running.isEmpty { answer["running_now"] = running }
        notes.append("This server's query_log only: for a cluster's, ask sql_query for clusterAllReplicas('cluster', system.query_log). The server writes it every 7.5 seconds or so: the last few may not be there yet.")
        answer["notes"] = notes
        return answer
    }

    private func clickHouseErrors(_ period: ToolPeriod, limit: Int) async -> [String: Any] {
        var notes: [String] = []
        var answer: [String: Any] = [:]
        if let failed = await rows("""
            SELECT exception_code AS code, count() AS n, countIf(type = 'ExceptionBeforeStart') AS before_start,
                   toUnixTimestamp(min(event_time)) AS first_at, toUnixTimestamp(max(event_time)) AS last_at,
                   left(any(exception), 500) AS message, left(any(query), 1000) AS example, arrayStringConcat(groupUniqArray(3)(user), ', ') AS users
            FROM system.query_log
            WHERE \(Self.clickHousePeriod(period)) AND type IN ('ExceptionBeforeStart', 'ExceptionWhileProcessing')
            GROUP BY exception_code ORDER BY n DESC LIMIT \(limit + 1)
            """, "system.query_log", &notes, hint: "It needs log_queries = 1 (the default) and SELECT on system.query_log") {
            answer["failed_queries"] = HealthShape.object([
                "source": "system.query_log of this server, by exception code",
                "errors": HealthShape.capped(failed, limit, "error codes", &notes).map { row in
                    Self.statement(row, keys: [("n", "count"), ("before_start", "before_start")], query: "example",
                                   extra: ["code": row["code"], "first": HealthShape.time(row["first_at"]), "last": HealthShape.time(row["last_at"]),
                                           "message": HealthShape.cut(row["message"]), "users": row["users"]])
                },
            ])
        }
        let since = Self.epoch(period.start), until = Self.epochUp(period.end)
        if let errors = await rows("""
            SELECT name, code, value AS n, toUnixTimestamp(last_error_time) AS last_at, left(last_error_message, 500) AS message
            FROM system.errors WHERE last_error_time >= toDateTime(\(since)) AND last_error_time <= toDateTime(\(until))
            ORDER BY value DESC LIMIT \(limit + 1)
            """, "system.errors", &notes) {
            answer["server_errors"] = HealthShape.object([
                "source": "system.errors",
                "about": "Errors last seen in the period; counts are totals since the server started.",
                "errors": HealthShape.capped(errors, limit, "errors", &notes).map { row in
                    HealthShape.object(["name": row["name"], "code": row["code"], "count": HealthShape.round(row["n"]), "last": HealthShape.time(row["last_at"]),
                                        "message": HealthShape.cut(row["message"])])
                },
            ])
        }
        if let queue = await rows("""
            SELECT database || '.' || table AS tbl, type, num_tries, toUnixTimestamp(last_attempt_time) AS last_at, left(last_exception, 500) AS message
            FROM system.replication_queue WHERE last_exception != '' ORDER BY num_tries DESC LIMIT 20
            """, "system.replication_queue", &notes), !queue.isEmpty {
            answer["replication_queue"] = queue.map { row in
                HealthShape.object(["table": row["tbl"], "type": row["type"], "tries": HealthShape.round(row["num_tries"]), "last_attempt": HealthShape.time(row["last_at"]),
                                    "message": HealthShape.cut(row["message"])])
            }
        }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }
}

/// PostgreSQL's server log as `pg_read_binary_file` reads it: stderr's lines (whose log_line_prefix starts with the
/// time, as the default `%m [%p] ` does) or jsonlog's.
enum PostgresLog {
    struct Entry: Equatable {
        var time: Date
        var level: String
        var message: String
        var statement: String?
        var state: String?
    }

    static func text(hex: String) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for character in hex.utf8 {
            let value: UInt8
            switch character {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): value = character - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): value = character - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): value = character - UInt8(ascii: "A") + 10
            default: continue
            }
            if let first = high {
                bytes.append(first << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func entries(_ text: String, json: Bool, timeZone: TimeZone) -> [Entry] {
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if json {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let stamp = object["timestamp"] as? String, let time = time(stamp, timeZone: timeZone),
                      let level = object["error_severity"] as? String else { continue }
                entries.append(Entry(time: time, level: level, message: object["message"] as? String ?? "", statement: object["statement"] as? String,
                                     state: object["state_code"] as? String))
                continue
            }
            guard let match = line.firstMatch(of: /^(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?: (?:[A-Za-z]{2,5}|[+-]\d{2}(?::?\d{2})?))?).*?\b(DEBUG\d?|INFO|NOTICE|WARNING|ERROR|LOG|FATAL|PANIC|STATEMENT|DETAIL|HINT|CONTEXT|QUERY|LOCATION):\s+(.*)$/) else {
                // A statement or message that goes on over lines.
                if line.first == "\t" || line.first == " ", !entries.isEmpty {
                    let more = line.trimmingCharacters(in: .whitespaces)
                    if entries[entries.count - 1].statement != nil { entries[entries.count - 1].statement! += " " + more }
                    else { entries[entries.count - 1].message += " " + more }
                }
                continue
            }
            let level = String(match.output.2)
            let message = String(match.output.3)
            switch level {
            case "STATEMENT":
                if let last = entries.indices.last, entries[last].statement == nil { entries[last].statement = message }
            case "DETAIL", "HINT", "CONTEXT", "QUERY", "LOCATION":
                continue
            default:
                guard let time = time(String(match.output.1), timeZone: timeZone) else { continue }
                entries.append(Entry(time: time, level: level, message: message))
            }
        }
        return entries
    }

    /// "2026-12-17 09:00:00.123 MSK", "2026-12-17 09:00:00 +03", "2026-12-17 09:00:00.123 UTC": a numeric zone as it
    /// is, UTC and GMT as themselves, any other name as the server's log_timezone.
    static func time(_ text: String, timeZone: TimeZone) -> Date? {
        guard text.count >= 19 else { return nil }
        let parts = (String(text.prefix(10)) + " " + String(text.dropFirst(11))).split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return nil }
        var zone = timeZone
        if parts.count > 2 {
            let name = parts[2]
            if name.first == "+" || name.first == "-" { zone = offset(name) ?? zone }
            else if ["UTC", "GMT", "Z"].contains(name.uppercased()) { zone = .gmt }
        }
        let clock = parts[1].split(separator: ".", maxSplits: 1).map(String.init)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let date = formatter.date(from: parts[0] + " " + clock[0]) else { return nil }
        let fraction = clock.count > 1 ? Double("0." + clock[1].filter(\.isNumber)) ?? 0 : 0
        return date.addingTimeInterval(fraction)
    }

    /// "+03", "-0530", "+05:30" as a zone.
    static func offset(_ text: String) -> TimeZone? {
        let sign = text.first == "-" ? -1 : 1
        let digits = text.dropFirst().filter(\.isNumber)
        guard digits.count == 2 || digits.count == 4, let hours = Int(digits.prefix(2)) else { return nil }
        let minutes = digits.count == 4 ? Int(digits.suffix(2)) ?? 0 : 0
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}
