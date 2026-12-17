import Databases
import Foundation
import MCP
@testable import StudioServers
import Synchronization
import Testing

/// The statements or commands a fake server was sent, and its answers by what they contain.
private final class FakeServer: Sendable {
    let sent = Mutex<[String]>([])
    let answers: [(String, [HealthShape.Row])]

    init(_ answers: [(String, [HealthShape.Row])] = []) { self.answers = answers }

    func run(_ sql: String) -> [HealthShape.Row] {
        sent.withLock { $0.append(sql) }
        return answers.first { sql.contains($0.0) }?.1 ?? []
    }

    var statements: [String] { sent.withLock { $0 } }
}

/// The commands a fake MongoDB was sent.
private final class SentCommands: Sendable {
    let list = Mutex<[BSON.Document]>([])
    func append(_ command: BSON.Document) { list.withLock { $0.append(command) } }
    var all: [BSON.Document] { list.withLock { $0 } }
}

private func at(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
private let hour = ToolPeriod(start: at("2026-12-17T09:00:00Z"), end: at("2026-12-17T10:00:00Z"))
private func epoch(_ text: String) -> String { String(Int(at(text).timeIntervalSince1970)) }
private func hex(_ text: String) -> String { Data(text.utf8).map { String(format: "%02x", $0) }.joined() }

private func value(_ any: Any?, _ path: String...) -> Any? {
    var current = any
    for key in path {
        if let index = Int(key), let array = current as? [Any] { current = index < array.count ? array[index] : nil }
        else { current = (current as? [String: Any])?[key] }
    }
    return current
}

private func notes(_ answer: [String: Any]) -> String { (answer["notes"] as? [String])?.joined(separator: "\n") ?? "" }

@Suite struct SQLHealthTests {
    /// Every statement the three tools send passes the read-only guard sql_query runs them through: one statement,
    /// none that manages the transaction, and on SQL Server nothing that could end the one rolled back.
    @Test(arguments: [SQLConnection.Engine.postgres, .mysql, .mssql, .clickhouse])
    func everyStatementPassesTheReadOnlyGuard(_ engine: SQLConnection.Engine) async throws {
        let fake = FakeServer([
            ("pg_extension", [["extension": "1.10", "version_num": "160004", "log_min": "500"]]),
            ("slow_query_log", [["variable_name": "slow_query_log", "value": "ON"], ["variable_name": "log_output", "value": "TABLE"]]),
            ("database_query_store_options", [["state": "READ_WRITE"]]),
            ("FROM pg_stat_activity WHERE cardinality", [["pid": "7", "blocked_by": "5"]]),
        ])
        let health = SQLHealth(engine: engine) { fake.run($0) }
        _ = await health.status(minSeconds: 5)
        _ = await health.slowQueries(hour, .init(minMS: 500, limit: 20, order: "max"))
        _ = await health.errors(hour, limit: 20, warnings: true)
        #expect(fake.statements.count > 5)
        for sql in fake.statements {
            #expect(SQLGuard.refusal(sql, engine: engine) == nil, "\(engine): \(sql)")
            let first = SQLGuard.statements(sql, engine: engine).first.flatMap { $0.split(whereSeparator: \.isWhitespace).first }?.uppercased()
            #expect(["SELECT", "SHOW", "WITH"].contains(first ?? ""), "\(engine): \(sql)")
        }
    }

    @Test func postgresSlowStatementsAreCumulativeAndTheLogGivesThePeriod() async throws {
        let log = """
            2026-12-17 09:10:00.123 UTC [101] LOG:  duration: 1200.500 ms  statement: SELECT * FROM orders WHERE id = 42
            2026-12-17 09:20:00 UTC [102] LOG:  duration: 800.000 ms  statement: SELECT * FROM orders
            \tWHERE id = 7
            2026-12-17 09:25:00.000 UTC [103] LOG:  duration: 100.000 ms  statement: SELECT 1
            2026-12-17 07:00:00.000 UTC [104] LOG:  duration: 5000.000 ms  statement: SELECT * FROM old
            """
        let fake = FakeServer([
            ("pg_extension", [["extension": "1.10", "version_num": "160004", "log_min": "500"]]),
            ("FROM pg_stat_statements s", [["db": "shop", "usr": "app", "calls": "12", "total_ms": "6000.123", "mean_ms": "500.01", "max_ms": "2400.7",
                                             "row_count": "120", "query": "SELECT *\n  FROM orders WHERE id = $1"]]),
            ("pg_stat_statements_info", [["reset": epoch("2026-12-01T00:00:00Z")]]),
            ("pg_ls_logdir", [["name": "postgresql-2026-12-17.log", "size": "600", "tz": "Europe/Moscow", "tail": hex(log)]]),
        ])
        let answer = await SQLHealth(engine: .postgres) { fake.run($0) }.slowQueries(hour, .init(minMS: 500, limit: 20, order: "total"))
        #expect(value(answer, "period", "since") as? String == "2026-12-17T09:00:00Z")
        #expect(value(answer, "cumulative", "since") as? String == "2026-12-01T00:00:00Z")
        let statement = try #require(value(answer, "cumulative", "statements", "0") as? [String: Any])
        #expect(statement["query"] as? String == "SELECT * FROM orders WHERE id = $1")
        #expect(statement["total_ms"] as? Int64 == 6000 && statement["mean_ms"] as? Int64 == 500 && statement["max_ms"] as? Int64 == 2401)
        #expect(statement["database"] as? String == "shop" && statement["rows"] as? Int64 == 120)
        // PostgreSQL 13 and later name the columns *_exec_time; the threshold and the order are the call's.
        let sent = try #require(fake.statements.first { $0.contains("FROM pg_stat_statements s") })
        #expect(sent.contains("max_exec_time >= 500.0") && sent.contains("ORDER BY total_exec_time DESC LIMIT 21"))

        // The log's two slow orders statements of the hour, the same but for their values, counted together.
        let logged = try #require(value(answer, "in_period", "statements") as? [[String: Any]])
        #expect(logged.count == 1)
        #expect(logged[0]["calls"] as? Int == 2 && logged[0]["max_ms"] as? Int64 == 1201 && logged[0]["total_ms"] as? Int64 == 2001)
        #expect(logged[0]["query"] as? String == "SELECT * FROM orders WHERE id = 42")
        #expect(logged[0]["first"] as? String == "2026-12-17T09:10:00Z" && logged[0]["last"] as? String == "2026-12-17T09:20:00Z")
        #expect((value(answer, "in_period", "source") as? String)?.contains("log_min_duration_statement = 500") == true)
    }

    @Test func postgresSaysHowToHaveWhatIsMissing() async {
        let fake = FakeServer([("pg_extension", [["version_num": "120000", "log_min": "-1"]])])
        let answer = await SQLHealth(engine: .postgres) { fake.run($0) }.slowQueries(hour, .init(minMS: 500, limit: 20, order: "total"))
        #expect(notes(answer).contains("CREATE EXTENSION pg_stat_statements"))
        #expect(notes(answer).contains("log_min_duration_statement is off"))
        #expect(answer["cumulative"] == nil && !fake.statements.contains { $0.contains("pg_ls_logdir") })

        // A role that may not read the log is told which rights it takes.
        let refused = SQLHealth(engine: .postgres) { sql in
            if sql.contains("pg_ls_logdir") { throw SQLFailure("permission denied for function pg_ls_logdir") }
            return []
        }
        let errors = await refused.errors(hour, limit: 20, warnings: false)
        #expect(notes(errors).contains("permission denied") && notes(errors).contains("pg_read_server_files"))
    }

    @Test func postgresLogErrorsAreGroupedWithTheirStatement() async throws {
        let log = """
            2026-12-17 12:30:00.000 MSK [105] ERROR:  relation "missing" does not exist at character 15
            2026-12-17 12:30:00.000 MSK [105] STATEMENT:  SELECT * FROM missing
            2026-12-17 12:31:00.000 MSK [106] ERROR:  relation "gone" does not exist at character 15
            2026-12-17 12:32:00.000 MSK [107] FATAL:  password authentication failed for user "bob"
            2026-12-17 12:33:00.000 MSK [108] WARNING:  there is no transaction in progress
            2026-12-17 08:00:00.000 MSK [109] ERROR:  before the period
            """
        let fake = FakeServer([
            ("pg_ls_logdir", [["name": "postgresql.log", "size": "600", "tz": "Europe/Moscow", "tail": hex(log)]]),
            ("FROM pg_stat_database", [["db": "shop", "deadlocks": "2", "rollbacks": "40", "reset": ""]]),
        ])
        let answer = await SQLHealth(engine: .postgres) { fake.run($0) }.errors(hour, limit: 20, warnings: false)
        let errors = try #require(value(answer, "log", "errors") as? [[String: Any]])
        #expect(errors.count == 2)
        #expect(errors[0]["count"] as? Int == 2 && errors[0]["level"] as? String == "ERROR")
        #expect(errors[0]["first"] as? String == "2026-12-17T09:30:00Z" && errors[0]["last"] as? String == "2026-12-17T09:31:00Z")
        #expect(errors[1]["level"] as? String == "FATAL")
        #expect(value(answer, "counters", "databases", "0", "deadlocks") as? Int64 == 2)
        let withWarnings = await SQLHealth(engine: .postgres) { fake.run($0) }.errors(hour, limit: 20, warnings: true)
        #expect((value(withWarnings, "log", "errors") as? [Any])?.count == 3)
    }

    @Test func postgresLogLines() {
        let utc = TimeZone.gmt
        let entries = PostgresLog.entries("""
            2026-12-17 09:00:00.250 +03 [1] user@db ERROR:  division by zero
            2026-12-17 09:00:01 UTC [2] LOG:  duration: 12.5 ms  statement: SELECT
            \t  1
            not a line of the log
            2026-12-17 09:00:02.000 MSK [3] DETAIL:  ignored
            """, json: false, timeZone: TimeZone(identifier: "Europe/Moscow")!)
        #expect(entries.count == 2)
        #expect(entries[0].time == at("2026-12-17T06:00:00Z").addingTimeInterval(0.25) && entries[0].message == "division by zero")
        #expect(entries[1].message == "duration: 12.5 ms  statement: SELECT 1")
        let json = PostgresLog.entries(#"{"timestamp":"2026-12-17 09:00:00.000 UTC","error_severity":"ERROR","state_code":"42P01","message":"relation \"x\" does not exist","statement":"SELECT * FROM x"}"#,
                                       json: true, timeZone: utc)
        #expect(json == [PostgresLog.Entry(time: at("2026-12-17T09:00:00Z"), level: "ERROR", message: "relation \"x\" does not exist", statement: "SELECT * FROM x", state: "42P01")])
        #expect(PostgresLog.text(hex: hex("Привет")) == "Привет")
    }

    @Test func clickHouseReadsTheQueryLogOfThePeriod() async throws {
        let fake = FakeServer([
            ("system.query_log", [["calls": "3", "total_ms": "3000", "mean_ms": "1000", "p95_ms": "1450.5", "max_ms": "1500", "rows_read": "100",
                                   "first_at": epoch("2026-12-17T09:05:00Z"), "last_at": epoch("2026-12-17T09:55:00Z"), "example": "SELECT\n  count()\nFROM hits"]]),
        ])
        let answer = await SQLHealth(engine: .clickhouse) { fake.run($0) }.slowQueries(hour, .init(minMS: 250, limit: 5, order: "max"))
        let sent = try #require(fake.statements.first { $0.contains("system.query_log") })
        #expect(sent.contains("event_time >= toDateTime(\(epoch("2026-12-17T09:00:00Z")))") && sent.contains("event_time <= toDateTime(\(epoch("2026-12-17T10:00:00Z")))"))
        #expect(sent.contains("query_duration_ms >= 250.0") && sent.contains("ORDER BY max_ms DESC LIMIT 6") && sent.contains("GROUP BY normalized_query_hash"))
        let statement = try #require(value(answer, "in_period", "statements", "0") as? [String: Any])
        #expect(statement["query"] as? String == "SELECT count() FROM hits" && statement["p95_ms"] as? Int64 == 1451)
        #expect(statement["first"] as? String == "2026-12-17T09:05:00Z" && statement["rows_read"] as? Int64 == 100)
        #expect(answer["min_ms"] as? Int64 == 250)
    }

    @Test func clickHouseErrorsByCode() async throws {
        let fake = FakeServer([
            ("type IN ('ExceptionBeforeStart'", [["code": "60", "n": "4", "before_start": "4", "message": "Code: 60. DB::Exception: Table default.x does not exist",
                                                  "first_at": epoch("2026-12-17T09:01:00Z"), "last_at": epoch("2026-12-17T09:02:00Z"), "users": "default"]]),
            ("system.errors", [["name": "UNKNOWN_TABLE", "code": "60", "n": "40", "last_at": epoch("2026-12-17T09:02:00Z"), "message": "Table default.x does not exist"]]),
        ])
        let answer = await SQLHealth(engine: .clickhouse) { fake.run($0) }.errors(hour, limit: 20, warnings: false)
        #expect(value(answer, "failed_queries", "errors", "0", "count") as? Int64 == 4)
        #expect(value(answer, "server_errors", "errors", "0", "name") as? String == "UNKNOWN_TABLE")
        #expect(fake.statements.contains { $0.contains("last_error_time >= toDateTime(\(epoch("2026-12-17T09:00:00Z")))") })
    }

    @Test func mysqlErrorLogIsGroupedByCodeAndMessage() async throws {
        let fake = FakeServer([
            ("performance_schema.error_log", [
                ["seen_at": epoch("2026-12-17T09:10:00Z"), "prio": "Error", "code": "MY-010584", "subsystem": "Repl", "message": "Replica SQL: Error 1062 at 5"],
                ["seen_at": epoch("2026-12-17T09:20:00Z"), "prio": "Error", "code": "MY-010584", "subsystem": "Repl", "message": "Replica SQL: Error 1062 at 9"],
                ["seen_at": epoch("2026-12-17T09:15:00Z"), "prio": "Error", "code": "MY-000001", "message": "Other"],
            ]),
            ("Aborted%", [["variable_name": "Aborted_connects", "value": "3"], ["variable_name": "Connection_errors_max_connections", "value": "0"]]),
        ])
        let answer = await SQLHealth(engine: .mysql) { fake.run($0) }.errors(hour, limit: 20, warnings: false)
        let entries = try #require(value(answer, "log", "entries") as? [[String: Any]])
        #expect(entries.count == 2 && entries[0]["count"] as? Int == 2 && entries[0]["code"] as? String == "MY-010584")
        #expect(entries[0]["first"] as? String == "2026-12-17T09:10:00Z" && entries[0]["last"] as? String == "2026-12-17T09:20:00Z")
        #expect(value(answer, "counters", "Aborted_connects") as? Int64 == 3 && value(answer, "counters", "Connection_errors_max_connections") == nil)
        #expect(fake.statements.contains { $0.contains("PRIO IN ('Error')") && $0.contains("FROM_UNIXTIME(\(epoch("2026-12-17T09:00:00Z")))") })
    }

    @Test func sqlServerConvertsThePeriodToItsLocalTimeAndNamesQueryStore() async throws {
        let fake = FakeServer([("database_query_store_options", [["state": "OFF"]])])
        let answer = await SQLHealth(engine: .mssql) { fake.run($0) }.slowQueries(hour, .init(minMS: 500, limit: 20, order: "mean"))
        let sent = try #require(fake.statements.first { $0.contains("sys.dm_exec_query_stats") })
        #expect(sent.contains("DATEADD(second, \(epoch("2026-12-17T09:00:00Z")), '19700101')") && sent.contains("max_elapsed_time >= 500000"))
        #expect(sent.contains("ORDER BY mean_ms DESC"))
        #expect(notes(answer).contains("QUERY_STORE = ON"))
    }

    @Test func statusShapesConnectionsAndBlockingChains() async throws {
        let fake = FakeServer([
            ("pg_postmaster_start_time", [["version": "16.4", "uptime": "86400.5", "db": "shop", "bytes": "1048576", "max": "100", "recovery": "false"]]),
            ("GROUP BY 1", [["state": "active", "n": "5"], ["state": "idle in transaction", "n": "2"], ["state": "idle", "n": "13"]]),
            ("FROM pg_stat_activity WHERE cardinality", [["pid": "7", "blocked_by": "5", "waiting": "30.25", "query": "UPDATE orders SET paid = true"]]),
            ("WHERE pid IN (5)", [["pid": "5", "state": "idle in transaction", "xact": "120", "query": "SELECT 1"]]),
            ("FROM pg_stat_database WHERE datname = current_database()", [["hit": "990", "disk_read": "10", "deadlocks": "1", "rollbacks": "3"]]),
        ])
        let answer = await SQLHealth(engine: .postgres) { fake.run($0) }.status(minSeconds: 5)
        #expect(value(answer, "connections", "total") as? Int == 20 && value(answer, "connections", "used_percent") as? Int64 == 20)
        #expect(value(answer, "blocking", "0", "state") as? String == "idle in transaction")
        #expect(value(answer, "blocked", "0", "waiting_s") as? Double == 30.3)
        #expect(value(answer, "cache_hit_percent") as? Int64 == 99 && value(answer, "uptime_s") as? Int64 == 86401)
        #expect(value(answer, "replication", "role") as? String == "primary" && answer["engine"] as? String == "PostgreSQL")
        #expect(fake.statements.contains { $0.contains("make_interval(secs => 5.0)") })
    }

    @Test func shapes() throws {
        #expect(HealthShape.normalized("SELECT * FROM t WHERE a = 'x' AND b = 42 AND c = $1") == "SELECT * FROM t WHERE a = ? AND b = ? AND c = ?")
        #expect(HealthShape.round(0.12345) as? Double == 0.12 && HealthShape.round(12.345) as? Double == 12.3 && HealthShape.round(123.5) as? Int64 == 124)
        #expect(HealthShape.cut(String(repeating: "a", count: 400))?.count == 301)
        #expect(throws: KafkaTools.Problem.self) { try HealthShape.options(["order": "fastest"], minMS: 1) }
        let options = try HealthShape.options(["limit": 500, "min_ms": .string("20")], minMS: 1)
        #expect(options.limit == 100 && options.minMS == 20 && options.order == "total")
    }

    @Test func toolsAreReadOnlyAndTakeAPeriod() {
        for engine in [SQLConnection.Engine.postgres, .clickhouse] {
            let tools = SQLTools(connection: SQLConnection(engine: engine, host: "127.0.0.1"), allowsWrites: true).tools
            for name in ["sql_status", "sql_slow_queries", "sql_errors"] {
                let tool = tools.first { $0.name == name }
                #expect(tool?.annotations.readOnlyHint == true, "\(name)")
            }
            #expect(tools.first { $0.name == "sql_slow_queries" }?.inputSchema.objectValue?["properties"]?.objectValue?["since"] != nil)
            #expect(tools.first { $0.name == "sql_query" }?.description?.contains("For a period") == true)
        }
        for name in ["mongodb_status", "mongodb_slow_queries", "mongodb_errors"] {
            #expect(MongoTools(uri: "mongodb://127.0.0.1:1", readOnly: false).tools.first { $0.name == name }?.annotations.readOnlyHint == true, "\(name)")
        }
        let redis = RedisTools(connection: SQLConnection(engine: .redis, host: "127.0.0.1"), allowsWrites: false).tools
        #expect(["redis_status", "redis_slowlog", "redis_errors"].allSatisfy { name in redis.contains { $0.name == name && $0.annotations.readOnlyHint == true } })
    }
}

@Suite struct MongoHealthTests {
    static let lines = [
        #"{"t":{"$date":"2026-12-17T09:10:00.000+00:00"},"s":"I","c":"COMMAND","id":51803,"ctx":"conn1","msg":"Slow query","attr":{"type":"command","ns":"shop.orders","command":{"find":"orders","filter":{"status":"open","city":"Paris"},"lsid":{"id":1},"$db":"shop"},"planSummary":"COLLSCAN","docsExamined":1000,"keysExamined":0,"nreturned":5,"queryHash":"ABCD1234","durationMillis":250}}"#,
        #"{"t":{"$date":"2026-12-17T12:15:00.000+03:00"},"s":"I","c":"COMMAND","id":51803,"ctx":"conn2","msg":"Slow query","attr":{"type":"command","ns":"shop.orders","command":{"find":"orders","filter":{"status":"paid","city":"Rome"},"$db":"shop"},"planSummary":"COLLSCAN","docsExamined":3000,"nreturned":1,"queryHash":"ABCD1234","durationMillis":450}}"#,
        #"{"t":{"$date":"2026-12-17T09:20:00.000Z"},"s":"I","c":"COMMAND","id":51803,"ctx":"conn3","msg":"Slow query","attr":{"type":"command","ns":"shop.orders","command":{"aggregate":"orders","pipeline":[{"$match":{"paid":true}},{"$group":{"_id":"$city"}}],"$db":"shop"},"durationMillis":120}}"#,
        #"{"t":{"$date":"2026-12-17T09:21:00.000Z"},"s":"I","c":"COMMAND","id":51803,"ctx":"conn3","msg":"Slow query","attr":{"ns":"shop.orders","command":{"find":"orders"},"durationMillis":50}}"#,
        #"{"t":{"$date":"2026-12-17T08:00:00.000Z"},"s":"I","c":"COMMAND","id":51803,"ctx":"conn3","msg":"Slow query","attr":{"ns":"shop.old","command":{"find":"old"},"durationMillis":900}}"#,
        #"{"t":{"$date":"2026-12-17T09:30:00.000Z"},"s":"E","c":"NETWORK","id":4615610,"ctx":"conn4","msg":"Failed to check socket connectivity","attr":{"error":"Connection reset"}}"#,
        #"{"t":{"$date":"2026-12-17T09:40:00.000Z"},"s":"E","c":"NETWORK","id":4615610,"ctx":"conn5","msg":"Failed to check socket connectivity","attr":{"error":"Broken pipe"}}"#,
        #"{"t":{"$date":"2026-12-17T09:45:00.000Z"},"s":"W","c":"CONTROL","id":22120,"ctx":"initandlisten","msg":"Access control is not enabled"}"#,
        #"{"t":{"$date":"2026-12-17T09:50:00.000Z"},"s":"F","c":"-","id":23081,"ctx":"conn6","msg":"Invariant failure"}"#,
        "2026-12-17T09:55:00.000+0000 I COMMAND [conn1] a line of MongoDB 4.2",
    ]

    fileprivate static func server(sent: SentCommands) -> MongoHealth {
        MongoHealth(topology: "sharded") { command, database in
            sent.append(command)
            switch command.keys.first {
            case "getLog": return ["log": .array(lines.map { .string($0) }), "ok": .double(1)]
            case "serverStatus":
                return ["version": .string("8.0.4"), "process": .string("mongos"), "uptime": .double(7200.4),
                        "connections": .document(["current": .int32(10), "available": .int32(90)]),
                        "asserts": .document(["regular": .int32(0), "user": .int32(12)])]
            case "listShards": return ["shards": .array([.document(["_id": .string("rs1"), "host": .string("rs1/h1:27018"), "state": .int32(1)])])]
            case "balancerStatus": return ["mode": .string("full"), "inBalancerRound": .bool(false)]
            case "currentOp":
                return ["inprog": .array([
                    .document(["opid": .string("rs1:123"), "desc": .string("conn5"), "op": .string("query"), "ns": .string("shop.orders"), "shard": .string("rs1"),
                               "microsecs_running": .int64(12_000_000), "command": .document(["find": .string("orders"), "lsid": .document(["id": .int32(1)])])]),
                    .document(["opid": .int32(9), "desc": .string("ReplWriterWorker-1"), "microsecs_running": .int64(60_000_000)]),
                    // currentOp's own fan-out to a shard, as mongos shows it.
                    .document(["opid": .string("rs1:124"), "desc": .string("conn7"), "op": .string("getmore"), "ns": .string("admin.$cmd"), "shard": .string("rs1"),
                               "microsecs_running": .int64(6_000_000), "command": .document(["getMore": .int64(42), "collection": .string("$cmd.aggregate")])]),
                ])]
            case "profile": return ["was": .int32(1), "slowms": .int32(100)]
            case "find":
                #expect(database == "shop")
                return ["cursor": .document(["firstBatch": .array([
                    .document(["ts": .date(Int64(at("2026-12-17T09:30:00Z").timeIntervalSince1970 * 1000)), "millis": .int32(300), "ns": .string("shop.orders"),
                               "op": .string("query"), "command": .document(["find": .string("orders"), "filter": .document(["status": .string("open")])]),
                               "planSummary": .string("IXSCAN { status: 1 }")]),
                ])])]
            default: throw KafkaTools.Problem("not authorized")
            }
        }
    }

    @Test func slowQueriesFromTheLogAndTheProfileGroupedByShape() async throws {
        let sent = SentCommands()
        let answer = await Self.server(sent: sent).slowQueries(hour, .init(minMS: 100, limit: 20, order: "total"), database: "shop")
        let logged = try #require(value(answer, "log", "operations") as? [[String: Any]])
        // The two finds of one shape (queryHash) together, the aggregate apart; the 50 ms one and the one before the period left out.
        #expect(logged.count == 2)
        #expect(logged[0]["calls"] as? Int == 2 && logged[0]["total_ms"] as? Int64 == 700 && logged[0]["max_ms"] as? Int64 == 450)
        #expect(logged[0]["command"] as? String == "find" && logged[0]["plan"] as? String == "COLLSCAN" && logged[0]["docs_examined"] as? Int64 == 4000)
        #expect(logged[0]["first"] as? String == "2026-12-17T09:10:00Z" && logged[0]["last"] as? String == "2026-12-17T09:15:00Z")
        #expect((logged[0]["example"] as? String)?.contains("Rome") == true && (logged[0]["example"] as? String)?.contains("lsid") == false)
        #expect(logged[1]["command"] as? String == "aggregate")
        #expect(notes(answer).contains("weren't JSON"))
        #expect(value(answer, "profile", "operations", "0", "plan") as? String == "IXSCAN { status: 1 }")
        #expect(value(answer, "running_now", "0", "opid") as? String == "rs1:123")
        let commands = sent.all
        let find = try #require(commands.first { $0.keys.first == "find" })
        #expect(find["filter"]?.document?["ts"]?.document?["$gte"] == .date(Int64(hour.start.timeIntervalSince1970 * 1000)))
        #expect(commands.first { $0.keys.first == "profile" }?["profile"] == .int32(-1))
    }

    @Test func theLogInMemorySaysWhereItBegins() async {
        let sent = SentCommands()
        let longer = ToolPeriod(start: at("2026-12-17T06:00:00Z"), end: at("2026-12-17T10:00:00Z"))
        let answer = await Self.server(sent: sent).slowQueries(longer, .init(minMS: 100, limit: 20, order: "total"), database: nil)
        #expect(notes(answer).contains("last 1024 log lines") && notes(answer).contains("2026-12-17T08:00:00Z"))
        #expect(notes(answer).contains("Give database"))
    }

    @Test func errorsAreGroupedByIdAndMessage() async throws {
        let sent = SentCommands()
        let answer = await Self.server(sent: sent).errors(hour, limit: 20, warnings: false)
        let entries = try #require(value(answer, "log", "entries") as? [[String: Any]])
        #expect(entries.count == 2)
        #expect(entries[0]["count"] as? Int == 2 && entries[0]["severity"] as? String == "error" && entries[0]["first"] as? String == "2026-12-17T09:30:00Z")
        #expect((entries[0]["details"] as? String)?.contains("Broken pipe") == true)
        #expect(entries[1]["severity"] as? String == "fatal")
        #expect(value(answer, "asserts", "user") as? Int64 == 12)
        let warned = await Self.server(sent: sent).errors(hour, limit: 20, warnings: true)
        #expect((value(warned, "log", "entries") as? [Any])?.count == 3)
    }

    @Test func statusOfASharedClusterThroughItsRouter() async throws {
        let sent = SentCommands()
        let answer = await Self.server(sent: sent).status(minSeconds: 5)
        #expect(answer["process"] as? String == "mongos" && value(answer, "connections", "used_percent") as? Int64 == 10)
        #expect(value(answer, "sharding", "shards", "0", "host") as? String == "rs1/h1:27018")
        #expect(value(answer, "sharding", "balancer", "mode") as? String == "full")
        let running = try #require(answer["running"] as? [[String: Any]])
        #expect(running.count == 1 && running[0]["running_s"] as? Int64 == 12 && (running[0]["command"] as? String)?.contains("lsid") == false)
        let currentOp = try #require(sent.all.first { $0.keys.first == "currentOp" })
        #expect(currentOp["microsecs_running"]?.document?["$gte"] == .int64(5_000_000))
    }

    @Test func replicaSetLag() {
        let status: BSON.Document = ["set": .string("rs0"), "members": .array([
            .document(["name": .string("a:27017"), "stateStr": .string("PRIMARY"), "health": .double(1), "optimeDate": .date(1_000_000)]),
            .document(["name": .string("b:27017"), "stateStr": .string("SECONDARY"), "health": .double(1), "optimeDate": .date(994_000), "pingMs": .int64(2)]),
        ])]
        let set = MongoHealth.replicaSet(status)
        #expect(value(set, "members", "1", "lag_s") as? Int64 == 6 && value(set, "members", "0", "lag_s") == nil)
    }

    @Test func onlyCommandsThatReadAreSent() async {
        let session = MongoSession()
        await #expect(throws: MongoError.self) { try await session.diagnostic(["dropDatabase": .int32(1)], database: "shop") }
        await #expect(throws: MongoError.self) { try await session.diagnostic(["profile": .int32(2)], database: "shop") }
    }
}

@Suite struct RedisHealthTests {
    static let info = """
        # Server\r\nredis_version:7.2.4\r\nredis_mode:standalone\r\nuptime_in_seconds:3600\r\n# Clients\r\nconnected_clients:50\r\nblocked_clients:1\r\nmaxclients:10000\r\n\
        # Memory\r\nused_memory:1048576\r\nused_memory_peak:2097152\r\nmaxmemory:4194304\r\nmaxmemory_policy:allkeys-lru\r\nmem_fragmentation_ratio:1.234\r\n\
        # Stats\r\nkeyspace_hits:900\r\nkeyspace_misses:100\r\nevicted_keys:3\r\ninstantaneous_ops_per_sec:120\r\n\
        # Replication\r\nrole:master\r\nconnected_slaves:1\r\nslave0:ip=10.0.0.2,port=6379,state=online,offset=900,lag=1\r\nmaster_repl_offset:1000\r\n\
        # Persistence\r\nrdb_last_bgsave_status:ok\r\naof_enabled:0\r\n# Keyspace\r\ndb0:keys=10,expires=2,avg_ttl=0\r\n
        """

    static func entry(_ id: Int64, _ time: String, _ microseconds: Int64, _ arguments: [String]) -> RedisReply {
        .array([.integer(id), .integer(Int64(at(time).timeIntervalSince1970)), .integer(microseconds), .array(arguments.map { .bulk(Data($0.utf8)) }),
                .bulk(Data("10.0.0.9:5000".utf8)), .bulk(Data())])
    }

    static func bulk(_ text: String) -> RedisReply { .bulk(Data(text.utf8)) }

    static let server = RedisHealth(cluster: false) { command in
        switch command.joined(separator: " ") {
        case "INFO": return bulk(info)
        case "SLOWLOG GET 1000":
            return .array([entry(3, "2026-12-17T09:30:00Z", 40_000, ["KEYS", "order:*"]), entry(2, "2026-12-17T09:20:00Z", 5000, ["GET", "a"]),
                           entry(1, "2026-12-17T09:10:00Z", 25_000, ["KEYS", "user:*"])])
        case "CONFIG GET slowlog-log-slower-than": return .array([bulk("slowlog-log-slower-than"), bulk("10000")])
        case "CONFIG GET slowlog-max-len": return .array([bulk("slowlog-max-len"), bulk("3")])
        case "INFO errorstats": return bulk("# Errorstats\r\nerrorstat_ERR:count=5\r\nerrorstat_WRONGTYPE:count=2\r\n")
        case "INFO stats": return bulk("total_error_replies:7\r\nrejected_connections:1\r\nevicted_keys:0\r\n")
        case "INFO persistence": return bulk("rdb_last_bgsave_status:err\r\naof_enabled:0\r\n")
        case "INFO commandstats":
            return bulk("cmdstat_get:calls=10,usec=5,usec_per_call=0.5,rejected_calls=1,failed_calls=0\r\ncmdstat_set:calls=3,rejected_calls=0,failed_calls=0\r\n")
        case "LATENCY LATEST": return .array([.array([bulk("command"), .integer(Int64(at("2026-12-17T09:30:00Z").timeIntervalSince1970)), .integer(120), .integer(300)])])
        default: throw KafkaTools.Problem("ERR unknown command")
        }
    }

    @Test func statusFromInfo() async {
        let answer = await Self.server.status()
        #expect(answer["version"] as? String == "7.2.4" && answer["hit_percent"] as? Int64 == 90)
        #expect(value(answer, "memory", "used_percent") as? Int64 == 25 && value(answer, "memory", "fragmentation_ratio") as? Double == 1.2)
        #expect(value(answer, "replication", "replicas", "0", "behind_bytes") as? Int64 == 100 && value(answer, "replication", "replicas", "0", "lag_s") as? Int64 == 1)
        #expect(value(answer, "clients", "used_percent") as? Double == 0.5 && value(answer, "keys", "db0", "keys") as? Int64 == 10)
        #expect(value(answer, "persistence", "aof") as? String == "off")
    }

    @Test func slowlogOfThePeriod() async throws {
        let answer = await Self.server.slowlog(hour, minMS: 10, limit: 20)
        #expect(answer["count"] as? Int == 2)
        let slowest = try #require(answer["slowest"] as? [[String: Any]])
        #expect(slowest[0]["command"] as? String == "KEYS order:*" && slowest[0]["ms"] as? Int64 == 40 && slowest[0]["client"] as? String == "10.0.0.9:5000")
        #expect(slowest[0]["client_name"] == nil)
        #expect(value(answer, "by_command", "0", "command") as? String == "KEYS" && value(answer, "by_command", "0", "calls") as? Int == 2)
        #expect((answer["source"] as? String)?.contains("10000 µs") == true)
        // All three it keeps fall in the hour: older ones may have been pushed out.
        #expect(notes(answer).contains("last 3 entries"))
    }

    @Test func errorsFromCounters() async {
        let answer = await Self.server.errors(hour)
        #expect(value(answer, "error_replies", "ERR") as? Int64 == 5 && value(answer, "error_replies", "WRONGTYPE") as? Int64 == 2)
        #expect(value(answer, "failing_commands", "0", "command") as? String == "get" && value(answer, "failing_commands", "0", "rejected") as? Int64 == 1)
        #expect((value(answer, "persistence") as? [String])?.first?.contains("RDB save failed") == true)
        #expect(value(answer, "latency", "0", "in_period") as? Bool == true && value(answer, "latency", "0", "max_ms") as? Int64 == 300)
        #expect(value(answer, "period", "until") as? String == "2026-12-17T10:00:00Z")
    }
}
