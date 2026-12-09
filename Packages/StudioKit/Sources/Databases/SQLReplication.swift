import Foundation

// Replication of PostgreSQL and MySQL/MariaDB: a primary's standbys and slots, a standby's receiver and replay, logical
// publications and subscriptions; a MySQL source's replicas and binary logs, a replica's channels and their threads.
// Read into one shape, changed with each engine's own statements.

/// What a server says of its replication.
public struct SQLReplication: Sendable, Equatable {
    public enum Engine: Sendable, Equatable { case postgres, mysql, mariadb }

    public var engine: Engine = .postgres
    /// PostgreSQL: in recovery, so a standby.
    public var isStandby = false
    /// The server's write position: PostgreSQL's current WAL LSN, MySQL's binary log file:position.
    public var position = ""
    /// Settings that matter here, in order.
    public var settings: [Setting] = []

    // PostgreSQL
    public var standbys: [Standby] = []
    public var slots: [Slot] = []
    public var receiver: Receiver?
    public var publications: [Publication] = []
    public var subscriptions: [Subscription] = []

    // MySQL, MariaDB
    public var channels: [Channel] = []
    public var replicas: [Replica] = []
    public var binaryLogs: [BinaryLog] = []
    public var executedGTIDs = ""
    public var readOnly = false
    /// Nil where the server has no super_read_only (MariaDB).
    public var superReadOnly: Bool?

    public init() {}

    public struct Setting: Sendable, Equatable, Identifiable {
        public var name: String
        public var value: String
        public var id: String { name }
    }

    /// A standby streaming from this primary (pg_stat_replication).
    public struct Standby: Sendable, Equatable, Identifiable {
        public var pid: String
        public var name: String
        public var client: String
        public var state: String
        public var sync: String
        public var replayLSN: String
        /// WAL bytes written here and not yet replayed there.
        public var behindBytes: Double?
        public var writeLag: Double?
        public var flushLag: Double?
        public var replayLag: Double?
        public var id: String { pid }
    }

    /// A replication slot: WAL kept for a standby or a logical consumer until it has read it.
    public struct Slot: Sendable, Equatable, Identifiable {
        public var name: String
        public var logical: Bool
        public var plugin: String
        public var database: String
        public var active: Bool
        public var temporary: Bool
        /// WAL bytes the slot keeps.
        public var retained: Double?
        /// reserved, extended, unreserved, lost.
        public var walStatus: String
        public var id: String { name }
    }

    /// A standby's view of the primary it follows (pg_stat_wal_receiver) and of its own replay.
    public struct Receiver: Sendable, Equatable {
        public var status: String
        public var sender: String
        public var slot: String
        public var receivedLSN: String
        public var replayedLSN: String
        /// Received and not yet replayed.
        public var replayBehindBytes: Double?
        /// Since the last transaction replayed was committed on the primary.
        public var replayAge: Double?
        /// Since the primary last spoke.
        public var sinceMessage: Double?
        /// not paused, pause requested, paused.
        public var pauseState: String
        public var paused: Bool { pauseState != "not paused" }
    }

    public struct Publication: Sendable, Equatable, Identifiable {
        public var name: String
        public var allTables: Bool
        public var tables: Int
        public var operations: [String]
        public var id: String { name }
    }

    public struct Subscription: Sendable, Equatable, Identifiable {
        public var name: String
        public var enabled: Bool
        public var publications: String
        /// Its apply worker runs.
        public var running: Bool
        public var receivedLSN: String
        public var sinceMessage: Double?
        public var id: String { name }
    }

    /// A source this MySQL server follows: one row of SHOW REPLICA STATUS.
    public struct Channel: Sendable, Equatable, Identifiable {
        /// "" for the default channel.
        public var name: String
        public var source: String
        public var user: String
        public var io: String
        public var sql: String
        public var behind: Double?
        public var ioError: String
        public var sqlError: String
        public var state: String
        public var sourceLog: String
        public var executedPosition: String
        public var retrievedGTIDs: String
        public var executedGTIDs: String
        public var autoPosition: Bool
        public var id: String { name }
        public var running: Bool { io == "Yes" && sql == "Yes" }
        public var stopped: Bool { io == "No" && sql == "No" }
    }

    /// A replica connected to this source.
    public struct Replica: Sendable, Equatable, Identifiable {
        public var serverID: String
        public var host: String
        public var uuid: String
        public var id: String { serverID }
    }

    public struct BinaryLog: Sendable, Equatable, Identifiable {
        public var name: String
        public var size: Double
        public var id: String { name }
    }

    public func setting(_ name: String) -> String? { settings.first { $0.name == name }?.value }

    /// MySQL's GTIDs written on this replica itself, not received from a source: its own server_uuid in what it executed.
    /// They stop another replica from following it once it is made the source.
    public var errantGTIDs: String? {
        guard engine == .mysql, !channels.isEmpty, let uuid = setting("server_uuid"), !uuid.isEmpty else { return nil }
        return executedGTIDs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.lowercased().hasPrefix(uuid.lowercased() + ":") }
    }
}

/// The statements that change replication, each engine's own.
public struct SQLReplicationStatements: Sendable {
    public let engine: SQLReplication.Engine

    public init(_ engine: SQLReplication.Engine) { self.engine = engine }

    private var access: SQLAccessStatements { SQLAccessStatements(engine == .postgres ? .postgres : engine == .mariadb ? .mariadb : .mysql) }
    private func literal(_ text: String) -> String { access.literal(text) }

    // MARK: PostgreSQL

    public var pauseReplay: String { "SELECT pg_wal_replay_pause()" }
    public var resumeReplay: String { "SELECT pg_wal_replay_resume()" }
    /// Ends recovery and waits up to a minute for it.
    public var promote: String { "SELECT pg_promote(true, 60)" }

    public func createSlot(_ name: String, logical: Bool, plugin: String = "pgoutput") -> String {
        logical ? "SELECT pg_create_logical_replication_slot(\(literal(name)), \(literal(plugin)))"
                : "SELECT pg_create_physical_replication_slot(\(literal(name)), true)"
    }

    public func dropSlot(_ name: String) -> String { "SELECT pg_drop_replication_slot(\(literal(name)))" }

    public func subscription(_ name: String, enabled: Bool) -> String {
        "ALTER SUBSCRIPTION \(access.identifier(name)) \(enabled ? "ENABLE" : "DISABLE")"
    }

    public func refresh(_ subscription: String) -> String { "ALTER SUBSCRIPTION \(access.identifier(subscription)) REFRESH PUBLICATION" }

    /// Which standbys a commit waits for, written to postgresql.auto.conf and read again; empty waits for none.
    public func synchronousStandbys(_ names: String) -> [String] {
        let names = names.trimmingCharacters(in: .whitespaces)
        return [names.isEmpty ? "ALTER SYSTEM RESET synchronous_standby_names" : "ALTER SYSTEM SET synchronous_standby_names = \(literal(names))",
                "SELECT pg_reload_conf()"]
    }

    // MARK: MySQL, MariaDB

    public enum Thread: Sendable { case io, sql }

    /// START or STOP REPLICA, one thread or both, of one channel: MySQL names it after FOR CHANNEL, MariaDB before the threads.
    public func replica(start: Bool, _ thread: Thread? = nil, channel: String = "") -> String {
        var text = start ? "START REPLICA" : "STOP REPLICA"
        let threads = thread.map { $0 == .io ? " IO_THREAD" : " SQL_THREAD" } ?? ""
        if engine == .mariadb {
            if !channel.isEmpty { text += " " + literal(channel) }
            return text + threads
        }
        return text + threads + (channel.isEmpty ? "" : " FOR CHANNEL \(literal(channel))")
    }

    /// Where the replica reads from; by GTID when `autoPosition`. MySQL needs the source's key for caching_sha2 without TLS.
    public func changeSource(host: String, port: Int, user: String, password: String, autoPosition: Bool, channel: String = "") -> String {
        if engine == .mariadb {
            let name = channel.isEmpty ? "" : " " + literal(channel)
            return "CHANGE MASTER\(name) TO MASTER_HOST = \(literal(host)), MASTER_PORT = \(port), MASTER_USER = \(literal(user)), "
                + "MASTER_PASSWORD = \(literal(password)), MASTER_USE_GTID = \(autoPosition ? "slave_pos" : "no")"
        }
        return "CHANGE REPLICATION SOURCE TO SOURCE_HOST = \(literal(host)), SOURCE_PORT = \(port), SOURCE_USER = \(literal(user)), "
            + "SOURCE_PASSWORD = \(literal(password)), SOURCE_AUTO_POSITION = \(autoPosition ? 1 : 0), GET_SOURCE_PUBLIC_KEY = 1"
            + (channel.isEmpty ? "" : " FOR CHANNEL \(literal(channel))")
    }

    /// Forgets the source: its settings and relay logs.
    public func forget(channel: String = "") -> String {
        if engine == .mariadb { return "RESET REPLICA" + (channel.isEmpty ? "" : " " + literal(channel)) + " ALL" }
        return "RESET REPLICA ALL" + (channel.isEmpty ? "" : " FOR CHANNEL \(literal(channel))")
    }

    public func readOnly(_ on: Bool, superReadOnly: Bool = false) -> String {
        "SET GLOBAL \(superReadOnly ? "super_read_only" : "read_only") = \(on ? "ON" : "OFF")"
    }

    /// Removes the binary logs before `file`.
    public func purge(before file: String) -> String { "PURGE BINARY LOGS TO \(literal(file))" }
}

extension SQLSession {
    public func replicationStatements() throws -> SQLReplicationStatements {
        switch try accessStatements().dialect {
        case .postgres: return SQLReplicationStatements(.postgres)
        case .mysql: return SQLReplicationStatements(.mysql)
        case .mariadb: return SQLReplicationStatements(.mariadb)
        case .clickhouse, .sqlserver: throw SQLFailure("Replication is read for PostgreSQL, MySQL and MariaDB.")
        }
    }

    public func replication() async throws -> SQLReplication {
        switch try replicationStatements().engine {
        case .postgres: try await postgresReplication()
        case .mysql: try await mysqlReplication(mariadb: false)
        case .mariadb: try await mysqlReplication(mariadb: true)
        }
    }

    /// The rows of the first statement the server takes: the newer names first, the older after.
    private func firstRows(_ statements: [String]) async -> SQLRows? {
        for statement in statements {
            if let result = try? await query(statement, maxRows: 5000) { return SQLRows(result) }
        }
        return nil
    }

    // MARK: PostgreSQL

    private func postgresReplication() async throws -> SQLReplication {
        var replication = SQLReplication()
        replication.engine = .postgres
        let head = SQLRows(try await query("""
            SELECT pg_is_in_recovery() AS standby,
                   CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_lsn() END::text AS position
            """, maxRows: 1)).first
        replication.isStandby = head["standby"] == "true" || head["standby"] == "t"
        replication.position = head["position"] ?? ""
        let names = ["wal_level", "max_wal_senders", "max_replication_slots", "synchronous_standby_names", "synchronous_commit",
                     "wal_keep_size", "max_slot_wal_keep_size", "hot_standby", "hot_standby_feedback", "primary_slot_name", "recovery_min_apply_delay"]
        let settings = SQLRows(try await query("SELECT name, setting, coalesce(unit, '') AS unit FROM pg_settings WHERE name IN (\(names.map { "'\($0)'" }.joined(separator: ", ")))", maxRows: 100))
        replication.settings = names.compactMap { name in
            settings.rows.first { $0["name"] == name }.map { row in
                let unit = row["unit"] ?? ""
                return SQLReplication.Setting(name: name, value: (row["setting"] ?? "") + (unit.isEmpty || row["setting"] == "-1" ? "" : " " + unit))
            }
        }
        if !replication.isStandby {
            let standbys = SQLRows(try await query("""
                SELECT pid, application_name, coalesce(host(client_addr), 'local') AS client, state, sync_state, coalesce(replay_lsn::text, '') AS replay_lsn,
                       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS behind,
                       extract(epoch FROM write_lag) AS write_lag, extract(epoch FROM flush_lag) AS flush_lag, extract(epoch FROM replay_lag) AS replay_lag
                FROM pg_stat_replication ORDER BY application_name, pid
                """, maxRows: 1000))
            replication.standbys = standbys.rows.map { row in
                SQLReplication.Standby(pid: row["pid"] ?? "", name: row["application_name"] ?? "", client: row["client"] ?? "", state: row["state"] ?? "",
                                       sync: row["sync_state"] ?? "", replayLSN: row["replay_lsn"] ?? "", behindBytes: row.number("behind"),
                                       writeLag: row.number("write_lag"), flushLag: row.number("flush_lag"), replayLag: row.number("replay_lag"))
            }
        } else {
            let receiver = SQLRows(try await query("""
                SELECT coalesce(r.status, 'stopped') AS status, coalesce(r.sender_host || ':' || r.sender_port, '') AS sender, coalesce(r.slot_name, '') AS slot,
                       coalesce(pg_last_wal_receive_lsn()::text, '') AS received, coalesce(pg_last_wal_replay_lsn()::text, '') AS replayed,
                       pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()) AS behind,
                       extract(epoch FROM now() - pg_last_xact_replay_timestamp()) AS age,
                       extract(epoch FROM now() - r.last_msg_receipt_time) AS since
                FROM (SELECT 1) AS one LEFT JOIN pg_stat_wal_receiver AS r ON true
                """, maxRows: 1)).first
            var pause = (try? await query("SELECT pg_get_wal_replay_pause_state()", maxRows: 1))?.rows.first?.first ?? nil
            if pause == nil {
                let paused = (try? await query("SELECT pg_is_wal_replay_paused()", maxRows: 1))?.rows.first?.first ?? nil
                pause = paused == "true" || paused == "t" ? "paused" : "not paused"
            }
            replication.receiver = SQLReplication.Receiver(status: receiver["status"] ?? "", sender: receiver["sender"] ?? "", slot: receiver["slot"] ?? "",
                                                           receivedLSN: receiver["received"] ?? "", replayedLSN: receiver["replayed"] ?? "",
                                                           replayBehindBytes: receiver.number("behind"), replayAge: receiver.number("age"),
                                                           sinceMessage: receiver.number("since"), pauseState: pause ?? "not paused")
        }
        let slots = SQLRows(try await query("""
            SELECT slot_name, slot_type, coalesce(plugin, '') AS plugin, coalesce(database, '') AS database, active, temporary, coalesce(wal_status, '') AS wal_status,
                   pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_receive_lsn() ELSE pg_current_wal_lsn() END, restart_lsn) AS retained
            FROM pg_replication_slots ORDER BY slot_name
            """, maxRows: 1000))
        replication.slots = slots.rows.map { row in
            SQLReplication.Slot(name: row["slot_name"] ?? "", logical: row["slot_type"] == "logical", plugin: row["plugin"] ?? "", database: row["database"] ?? "",
                                active: row["active"] == "true" || row["active"] == "t", temporary: row["temporary"] == "true" || row["temporary"] == "t",
                                retained: row.number("retained"), walStatus: row["wal_status"] ?? "")
        }
        if let publications = try? await query("""
            SELECT p.pubname, p.puballtables, p.pubinsert, p.pubupdate, p.pubdelete, p.pubtruncate,
                   (SELECT count(*) FROM pg_publication_tables t WHERE t.pubname = p.pubname) AS tables
            FROM pg_publication p ORDER BY p.pubname
            """, maxRows: 1000) {
            replication.publications = SQLRows(publications).rows.map { row in
                let operations = [("pubinsert", "insert"), ("pubupdate", "update"), ("pubdelete", "delete"), ("pubtruncate", "truncate")]
                    .filter { row[$0.0] == "true" || row[$0.0] == "t" }.map(\.1)
                return SQLReplication.Publication(name: row["pubname"] ?? "", allTables: row["puballtables"] == "true" || row["puballtables"] == "t",
                                                  tables: Int(row["tables"] ?? "") ?? 0, operations: operations)
            }
        }
        // Not subconninfo: it holds the password, and only superusers may read it.
        if let subscriptions = try? await query("""
            SELECT s.subname, s.subenabled, array_to_string(s.subpublication, ', ') AS publications, st.pid,
                   coalesce(st.received_lsn::text, '') AS received, extract(epoch FROM now() - st.last_msg_receipt_time) AS since
            FROM pg_subscription s LEFT JOIN pg_stat_subscription st ON st.subid = s.oid AND st.relid IS NULL
            WHERE s.subdbid = (SELECT oid FROM pg_database WHERE datname = current_database()) ORDER BY s.subname
            """, maxRows: 1000) {
            replication.subscriptions = SQLRows(subscriptions).rows.map { row in
                SQLReplication.Subscription(name: row["subname"] ?? "", enabled: row["subenabled"] == "true" || row["subenabled"] == "t",
                                            publications: row["publications"] ?? "", running: row["pid"] != nil, receivedLSN: row["received"] ?? "",
                                            sinceMessage: row.number("since"))
            }
        }
        return replication
    }

    // MARK: MySQL, MariaDB

    private func mysqlReplication(mariadb: Bool) async throws -> SQLReplication {
        var replication = SQLReplication()
        replication.engine = mariadb ? .mariadb : .mysql
        let names = ["server_id", "server_uuid", "log_bin", "binlog_format", "gtid_mode", "enforce_gtid_consistency", "gtid_strict_mode",
                     "gtid_domain_id", "sync_binlog", "binlog_expire_logs_seconds", "expire_logs_days", "rpl_semi_sync_source_enabled",
                     "rpl_semi_sync_master_enabled", "read_only", "super_read_only", "gtid_executed", "gtid_current_pos", "gtid_slave_pos", "report_host"]
        let variables = SQLRows(try await query("SHOW GLOBAL VARIABLES WHERE Variable_name IN (\(names.map { "'\($0)'" }.joined(separator: ", ")))", maxRows: 100))
            .pairs("variable_name", "value")
        replication.readOnly = variables["read_only"] == "ON"
        replication.superReadOnly = variables["super_read_only"].map { $0 == "ON" }
        replication.executedGTIDs = (variables["gtid_executed"] ?? variables["gtid_current_pos"] ?? "").replacingOccurrences(of: "\n", with: "")
        let shown = ["server_id", "server_uuid", "log_bin", "binlog_format", "gtid_mode", "enforce_gtid_consistency", "gtid_strict_mode", "gtid_domain_id",
                     "sync_binlog", "binlog_expire_logs_seconds", "expire_logs_days", "rpl_semi_sync_source_enabled", "rpl_semi_sync_master_enabled", "gtid_slave_pos"]
        replication.settings = shown.compactMap { name in variables[name].map { SQLReplication.Setting(name: name, value: $0) } }

        let status = await firstRows(mariadb ? ["SHOW ALL REPLICAS STATUS", "SHOW ALL SLAVES STATUS"] : ["SHOW REPLICA STATUS", "SHOW SLAVE STATUS"])
        replication.channels = (status?.rows ?? []).compactMap { row in
            func value(_ names: String...) -> String { names.lazy.compactMap { row[$0] }.first ?? "" }
            let host = value("source_host", "master_host")
            guard !host.isEmpty else { return nil }
            let file = value("source_log_file", "master_log_file")
            return SQLReplication.Channel(
                name: value("channel_name", "connection_name"), source: host + ":" + value("source_port", "master_port"), user: value("source_user", "master_user"),
                io: value("replica_io_running", "slave_io_running"), sql: value("replica_sql_running", "slave_sql_running"),
                behind: row.number("seconds_behind_source") ?? row.number("seconds_behind_master"),
                ioError: value("last_io_error"), sqlError: value("last_sql_error"), state: value("replica_sql_running_state", "slave_sql_running_state"),
                sourceLog: file.isEmpty ? "" : file + ":" + value("read_source_log_pos", "read_master_log_pos"),
                executedPosition: value("relay_source_log_file", "relay_master_log_file") + ":" + value("exec_source_log_pos", "exec_master_log_pos"),
                retrievedGTIDs: value("retrieved_gtid_set", "gtid_io_pos").replacingOccurrences(of: "\n", with: ""),
                executedGTIDs: value("executed_gtid_set").replacingOccurrences(of: "\n", with: ""),
                autoPosition: value("auto_position") == "1" || ["slave_pos", "current_pos"].contains(value("using_gtid").lowercased().replacingOccurrences(of: " ", with: "_")))
        }
        let replicas = await firstRows(mariadb ? ["SHOW REPLICA HOSTS", "SHOW SLAVE HOSTS"] : ["SHOW REPLICAS", "SHOW SLAVE HOSTS"])
        replication.replicas = (replicas?.rows ?? []).map { row in
            let host = row["host"] ?? ""
            return SQLReplication.Replica(serverID: row["server_id"] ?? "", host: host.isEmpty ? "—" : host + (row["port"].map { ":\($0)" } ?? ""),
                                          uuid: row["replica_uuid"] ?? row["slave_uuid"] ?? "")
        }
        if let position = await firstRows(["SHOW BINARY LOG STATUS", "SHOW BINLOG STATUS", "SHOW MASTER STATUS"])?.first, let file = position["file"] {
            replication.position = file + ":" + (position["position"] ?? "")
        }
        if variables["log_bin"] == "ON", let logs = try? await query("SHOW BINARY LOGS", maxRows: 10_000) {
            replication.binaryLogs = SQLRows(logs).rows.compactMap { row in
                row["log_name"].map { SQLReplication.BinaryLog(name: $0, size: row.number("file_size") ?? 0) }
            }
        }
        return replication
    }
}
