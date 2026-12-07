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
        #expect(described.contains("\"primary_key\" : true"), "\(engine): \(described)")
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
    #expect(text(inserted).contains("\"inserted\" : 2"), "\(text(inserted))")
    let found = text(await tools.call("mongodb_find", place.merging(["filter": "{ n: { $gt: 1 } }", "projection": "{ _id: 0 }"]) { $1 }))
    #expect(found.hasPrefix("1 document\n") && found.contains(#"name: "Bob""#), "\(found)")
    #expect(text(await tools.call("mongodb_count", place)).contains("\"count\" : 2"))
    let updated = text(await tools.call("mongodb_update", place.merging(["filter": "{}", "update": "{ $inc: { n: 10 } }", "many": true]) { $1 }))
    #expect(updated.contains("\"modified\" : 2"), "\(updated)")
    let grouped = text(await tools.call("mongodb_aggregate", place.merging(["pipeline": "[{ $group: { _id: null, total: { $sum: '$n' } } }]"]) { $1 }))
    #expect(grouped.contains("total: 23"), "\(grouped)")
    #expect(text(await tools.call("mongodb_collection_schema", place)).contains("\"path\" : \"born\""))
    #expect(await tools.call("mongodb_delete", place.merging(["filter": "{}"]) { $1 }).isError == true)
    #expect(text(await tools.call("mongodb_create_index", place.merging(["keys": "{ name: 1 }"]) { $1 })).contains("name_1"))
    #expect(text(await tools.call("mongodb_collection_indexes", place)).contains("name_1"))
    #expect(text(await tools.call("mongodb_explain", place.merging(["filter": "{ name: 'Ann' }"]) { $1 })).contains("IXSCAN"))
    #expect(text(await tools.call("mongodb_delete", place.merging(["filter": "{ name: 'Ann' }"]) { $1 })).contains("\"deleted\" : 1"))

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
