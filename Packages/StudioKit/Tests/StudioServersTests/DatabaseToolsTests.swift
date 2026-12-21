import Databases
import Foundation
import MCP
@testable import StudioServers
import Testing

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

@Test func writingToolsAreOfferedOnlyWhenAllowed() {
    let connection = SQLConnection(engine: .postgres, host: "127.0.0.1")
    #expect(!SQLTools(connection: connection, allowsWrites: false).tools.contains { $0.name == "sql_execute" })
    #expect(SQLTools(connection: connection, allowsWrites: false).tools.allSatisfy { $0.annotations.readOnlyHint == true })
    #expect(SQLTools(connection: connection, allowsWrites: true).tools.contains { $0.name == "sql_execute" })
    let mongo = MongoTools(uri: "mongodb://127.0.0.1:1", readOnly: true).tools
    #expect(mongo.allSatisfy { $0.annotations.readOnlyHint == true } && !mongo.contains { $0.name == "mongodb_delete" })
    #expect(MongoTools(uri: "mongodb://127.0.0.1:1", readOnly: false).tools.contains { $0.name == "mongodb_update" })
    let writes = MongoTools(uri: "mongodb://127.0.0.1:1", readOnly: false).tools.filter { $0.annotations.readOnlyHint == false }
    #expect(Set(writes.map(\.name)).isSuperset(of: ["mongodb_insert", "mongodb_update", "mongodb_delete"]))
    let redis = SQLConnection(engine: .redis, host: "127.0.0.1")
    #expect(!RedisTools(connection: redis, allowsWrites: false).tools.contains { $0.name == "redis_execute" })
    #expect(RedisTools(connection: redis, allowsWrites: true).tools.contains { $0.name == "redis_execute" && $0.annotations.readOnlyHint == false })
}

@Test func sqlServersReadTheEnvironmentToolboxUsed() {
    let found = SQLConnection.from(environment: ["MSSQL_HOST": "db", "MSSQL_PORT": "1433", "MSSQL_USER": "sa", "MSSQL_READ_ONLY": "true"])
    #expect(found?.connection.engine == .mssql && found?.readOnly == true)
    #expect(SQLConnection.from(environment: ["POSTGRES_HOST": "db"])?.readOnly == false)
}

/// `STUDIO_TOOLS_LIVE` lists `engine=host:port:user:password[:database]` separated by spaces, for postgres, mysql and
/// mssql: each gets a scratch table, read through sql_query, which must not write.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_TOOLS_LIVE"] != nil))
func sqlToolsQueryReadOnlyAndExecuteWhenAllowed() async throws {
    for entry in ProcessInfo.processInfo.environment["STUDIO_TOOLS_LIVE"]!.split(separator: " ") {
        let pair = entry.split(separator: "=", maxSplits: 1).map(String.init)
        let parts = pair[1].split(separator: ":").map(String.init)
        let engine = try #require(SQLConnection.Engine(rawValue: pair[0]))
        let connection = SQLConnection(engine: engine, host: parts[0], port: Int(parts[1]), database: parts.count > 4 ? parts[4] : "", user: parts[2], password: parts[3])
        let tools = SQLTools(connection: connection, allowsWrites: true)
        let table = "ai_studio_tool_\(UUID().uuidString.prefix(6).lowercased())"
        let made = await tools.call("sql_execute", ["sql": .string("CREATE TABLE \(table) (id INT PRIMARY KEY, name VARCHAR(20))")])
        #expect(made.isError != true, "\(engine): \(text(made))")
        #expect(await tools.call("sql_execute", ["sql": .string("INSERT INTO \(table) VALUES (1, 'Ann')")]).isError != true)
        let read = await tools.call("sql_query", ["sql": .string("SELECT name FROM \(table)")])
        #expect(text(read).contains("\"Ann\""), "\(engine): \(text(read))")
        let write = await tools.call("sql_query", ["sql": .string("INSERT INTO \(table) VALUES (2, 'Bob')")])
        let created = await tools.call("sql_query", ["sql": .string("CREATE TABLE \(table)_x (id INT)")])
        let count = await tools.call("sql_query", ["sql": .string("SELECT COUNT(*) AS n FROM \(table)")])
        #expect(text(count).contains("\"1\""), "\(engine): wrote through sql_query: \(text(write)) \(text(count))")
        let tables = text(await tools.call("sql_list_tables", [:]))
        #expect(tables.contains(table) && !tables.contains("\(table)_x"), "\(engine): \(text(created))")
        let described = text(await tools.call("sql_describe_table", ["schema": .string(engine == .postgres ? "public" : engine == .mssql ? "dbo" : parts[4]), "table": .string(table)]))
        #expect(described.contains("\"primary_key\":true"), "\(engine): \(described)")
        #expect(await tools.call("sql_execute", ["sql": .string("DROP TABLE \(table)")]).isError != true)
        await tools.close()
    }
}

/// `STUDIO_MONGO_LIVE` is a MongoDB connection string; a scratch database is made and dropped.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"] != nil))
func mongoToolsReadAndWriteInMongoshSyntax() async throws {
    let uri = ProcessInfo.processInfo.environment["STUDIO_MONGO_LIVE"]!
    let database = Value.string("ai_studio_tool_\(UUID().uuidString.prefix(6).lowercased())")
    let place: [String: Value] = ["database": database, "collection": "people"]
    let tools = MongoTools(uri: uri, readOnly: false)
    let inserted = await tools.call("mongodb_insert", place.merging(["documents": "[{ name: 'Ann', born: ISODate('1990-05-01'), n: 1 }, { name: 'Bob', n: 2 }]"]) { $1 })
    #expect(text(inserted).contains("\"inserted\":2"), "\(text(inserted))")
    let found = text(await tools.call("mongodb_find", place.merging(["filter": "{ n: { $gt: 1 } }", "projection": "{ _id: 0 }"]) { $1 }))
    #expect(found.hasPrefix("1 document\n") && found.contains(#"name: "Bob""#), "\(found)")
    #expect(text(await tools.call("mongodb_count", place)).contains("\"count\":2"))
    let updated = text(await tools.call("mongodb_update", place.merging(["filter": "{}", "update": "{ $inc: { n: 10 } }", "many": true]) { $1 }))
    #expect(updated.contains("\"modified\":2"), "\(updated)")
    let grouped = text(await tools.call("mongodb_aggregate", place.merging(["pipeline": "[{ $group: { _id: null, total: { $sum: '$n' } } }]"]) { $1 }))
    #expect(grouped.contains("total: 23"), "\(grouped)")
    #expect(text(await tools.call("mongodb_collection_schema", place)).contains("\"path\":\"born\""))
    #expect(await tools.call("mongodb_delete", place.merging(["filter": "{}"]) { $1 }).isError == true)
    #expect(text(await tools.call("mongodb_create_index", place.merging(["keys": "{ name: 1 }"]) { $1 })).contains("name_1"))
    #expect(text(await tools.call("mongodb_collection_indexes", place)).contains("name_1"))
    #expect(text(await tools.call("mongodb_explain", place.merging(["filter": "{ name: 'Ann' }"]) { $1 })).contains("IXSCAN"))
    #expect(text(await tools.call("mongodb_delete", place.merging(["filter": "{ name: 'Ann' }"]) { $1 })).contains("\"deleted\":1"))

    let reading = MongoTools(uri: uri, readOnly: true)
    #expect(await reading.call("mongodb_aggregate", place.merging(["pipeline": "[{ $out: 'copy' }]"]) { $1 }).isError == true)
    #expect(await reading.call("mongodb_insert", place.merging(["documents": "{}"]) { $1 }).isError == true)
    await reading.close()

    let session = MongoSession()
    _ = try await session.connect(uri)
    try await session.dropDatabase(database.stringValue ?? "")
    await session.close()
    await tools.close()
}

/// `STUDIO_CLICKHOUSE_TOOLS_LIVE` is `host:port:user:password`; a scratch table is made and dropped.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_CLICKHOUSE_TOOLS_LIVE"] != nil))
func clickHouseToolsQueryWithReadonly() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_CLICKHOUSE_TOOLS_LIVE"]!.split(separator: ":").map(String.init)
    let found = try #require(SQLConnection.from(environment: ["CLICKHOUSE_HOST": parts[0], "CLICKHOUSE_PORT": parts[1], "CLICKHOUSE_USER": parts[2],
                                                              "CLICKHOUSE_PASSWORD": parts[3], "CLICKHOUSE_ALLOW_WRITE_ACCESS": "true"]))
    let tools = SQLTools(connection: found.connection, allowsWrites: !found.readOnly)
    let table = "ai_studio_tool_\(UUID().uuidString.prefix(6).lowercased())"
    let made = await tools.call("sql_execute", ["sql": .string("CREATE TABLE \(table) (id UInt32, name String) ENGINE = MergeTree ORDER BY id")])
    #expect(made.isError != true, "\(text(made))")
    #expect(await tools.call("sql_execute", ["sql": .string("INSERT INTO \(table) VALUES (1, 'Ann')")]).isError != true)
    #expect(text(await tools.call("sql_query", ["sql": .string("SELECT name FROM \(table)")])).contains("\"Ann\""))
    let write = await tools.call("sql_query", ["sql": .string("INSERT INTO \(table) VALUES (2, 'Bob')")])
    let drop = await tools.call("sql_query", ["sql": .string("DROP TABLE \(table)")])
    #expect(write.isError == true && drop.isError == true, "\(text(write)) \(text(drop))")
    #expect(text(await tools.call("sql_query", ["sql": .string("SELECT count() FROM \(table)")])).contains("\"1\""))
    #expect(await tools.call("sql_execute", ["sql": .string("DROP TABLE \(table)")]).isError != true)
    await tools.close()
}

/// `STUDIO_REDIS_TOOLS_LIVE` is `host:port[:password]`; scratch keys are made and deleted.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REDIS_TOOLS_LIVE"] != nil))
func redisToolsReadAlwaysAndWriteWhenAllowed() async throws {
    let parts = ProcessInfo.processInfo.environment["STUDIO_REDIS_TOOLS_LIVE"]!.split(separator: ":").map(String.init)
    var environment = ["REDIS_HOST": parts[0], "REDIS_PORT": parts[1]]
    if parts.count > 2 { environment["REDIS_PWD"] = parts[2] }
    let writable = try #require(SQLConnection.from(environment: environment))
    #expect(!writable.readOnly)
    environment["REDIS_READ_ONLY"] = "true"
    let reading = try #require(SQLConnection.from(environment: environment))
    #expect(reading.readOnly)
    let prefix = "ai-studio-tool-\(UUID().uuidString.prefix(6).lowercased())"
    let tools = RedisTools(connection: writable.connection, allowsWrites: true)
    #expect(text(await tools.call("redis_execute", ["command": .string("HSET \(prefix):user name Ann city \"Нижний Новгород\"")])) == "(integer) 2")
    #expect(await tools.call("redis_execute", ["command": .string("RPUSH \(prefix):list a b c")]).isError != true)
    let value = text(await tools.call("redis_get", ["key": .string("\(prefix):user")]))
    #expect(value.contains("\"type\":\"hash\"") && value.contains("Нижний Новгород"), "\(value)")
    let scan = text(await tools.call("redis_scan", ["pattern": .string("\(prefix):*"), "count": 1000]))
    #expect(scan.contains("\(prefix):list") && scan.contains("\(prefix):user"), "\(scan)")
    #expect(text(await tools.call("redis_command", ["command": .string("LRANGE \(prefix):list 0 -1")])) == "1) \"a\"\n2) \"b\"\n3) \"c\"")
    #expect(await tools.call("redis_command", ["command": .string("DEL \(prefix):list")]).isError == true)
    #expect(text(await tools.call("redis_info", [:])).contains("\"version\""))
    await tools.close()

    let readOnly = RedisTools(connection: reading.connection, allowsWrites: false)
    #expect(!readOnly.tools.contains { $0.name == "redis_execute" })
    let refused = await readOnly.call("redis_command", ["command": .string("FLUSHDB")])
    #expect(refused.isError == true && text(refused).contains("read-only"))
    await readOnly.close()

    let cleanup = RedisTools(connection: writable.connection, allowsWrites: true)
    _ = await cleanup.call("redis_execute", ["command": .string("DEL \(prefix):user \(prefix):list")])
    await cleanup.close()
}

@Test func compareColumnsFlagsNewRequiredValues() throws {
    func column(_ name: String, nullable: Bool) throws -> SQLSession.ColumnInfo {
        let data = try JSONSerialization.data(withJSONObject: [
            "name": name, "type": "int", "nullable": nullable, "primaryKey": false
        ])
        return try JSONDecoder().decode(SQLSession.ColumnInfo.self, from: data)
    }
    let report = try SQLTools.compareColumns(
        [column("old", nullable: true), column("id", nullable: true)],
        [column("id", nullable: false), column("count", nullable: false), column("extra", nullable: true)])
    #expect(report["dropped"] as? [String] == ["old"])
    #expect(report["added"] as? [String] == ["count", "extra"])
    #expect(report["check_backfill"] as? [String] == ["id", "count"])
}

@Test func migrationChecklistChecksExistingNullsAndIgnoresIndexCounters() throws {
    func column(_ value: String) throws -> SQLSession.ColumnInfo {
        try JSONDecoder().decode(SQLSession.ColumnInfo.self, from: Data(value.utf8))
    }
    let old = try column(#"{"name":"amount","type":"int","nullable":true,"primaryKey":false}"#)
    let new = try column(#"{"name":"amount","type":"bigint","nullable":false,"default":"0","primaryKey":false}"#)
    let dropped = try column(#"{"name":"legacy","type":"int","nullable":true,"primaryKey":false}"#)
    let original = SQLSession.IndexInfo(name: "idx", columns: "amount", unique: true, primary: false)
    var current = original
    current.scans = 100
    current.size = 9999
    let unchanged = SQLTools.migrationPlan([old], [old], oldIndexes: [original], newIndexes: [current])
    #expect((unchanged["migration_checklist"] as? [[String: Any]])?.isEmpty == true)
    current.partial = "amount > 0"
    let plan = SQLTools.migrationPlan([old, dropped], [new], oldIndexes: [original], newIndexes: [current])
    let steps = try #require(plan["migration_checklist"] as? [[String: Any]]).compactMap { $0["action"] as? String }
    #expect(plan["check_backfill"] as? [String] == ["amount"])
    #expect(steps.contains("check_duplicates_before_unique_indexes"))
    #expect(steps.contains("review_index_rebuilds"))
    #expect(steps.contains("validate_type_conversions"))
    #expect(steps.last == "remove_columns_after_consumer_migration")
}
