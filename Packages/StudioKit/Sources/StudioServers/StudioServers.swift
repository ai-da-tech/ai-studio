import Databases
import Foundation
import Kafka
import MCP

/// The MCP servers built into AI Studio, served on stdin and stdout: `AIStudio mcp kafka`, `mcp sql`, `mcp mongodb`.
public enum StudioServers {
    public static func run(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) async -> Int32 {
        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return 2
        }
        guard let kind = arguments.first else { return fail("Which server? kafka, sql or mongodb") }
        switch kind {
        case "kafka":
            guard let connection = KafkaConnection.from(environment: environment, arguments: Array(arguments.dropFirst())) else {
                return fail("Set BOOTSTRAP_SERVERS (host:port, comma-separated).")
            }
            let tools = KafkaTools(connection: connection, allowsWrites: environment["KAFKA_ALLOW_WRITES"]?.lowercased() == "true")
            defer { Task { await tools.close() } }
            return await serve("kafka", instructions: "Kafka through AI Studio: topics, messages, consumer groups and lag. Reading never commits offsets.",
                               tools: tools.tools) { await tools.call($0, $1) }
        case "sql":
            guard let found = SQLConnection.from(environment: environment), found.connection.engine != .redis, found.connection.engine != .clickhouse else {
                return fail("Set POSTGRES_HOST, MYSQL_HOST or MSSQL_HOST, with _PORT, _DATABASE, _USER and _PASSWORD.")
            }
            let tools = SQLTools(connection: found.connection, allowsWrites: !found.readOnly)
            let engine = found.connection.engine.title
            let result = await serve("sql", instructions: "\(engine) through AI Studio: tables, columns and indexes, read-only queries and plans\(found.readOnly ? "" : ", and statements that change data when needed").",
                                     tools: tools.tools) { await tools.call($0, $1) }
            await tools.close()
            return result
        case "mongodb":
            guard let uri = environment["MDB_MCP_CONNECTION_STRING"], !uri.isEmpty else { return fail("Set MDB_MCP_CONNECTION_STRING.") }
            let readOnly = environment["MDB_MCP_READ_ONLY"]?.lowercased() == "true"
            let tools = MongoTools(uri: uri, readOnly: readOnly)
            let result = await serve("mongodb", instructions: "MongoDB through AI Studio: databases, collections, schema, find, aggregate, indexes and explain\(readOnly ? "" : ", and inserts, updates and deletes"). Filters, pipelines and documents are written as in mongosh.",
                                     tools: tools.tools) { await tools.call($0, $1) }
            await tools.close()
            return result
        default:
            return fail("No built-in server \(kind).")
        }
    }

    private static func serve(_ name: String, instructions: String, tools: [Tool],
                              call: @escaping @Sendable (String, [String: Value]) async -> CallTool.Result) async -> Int32 {
        let server = Server(name: "ai-studio-\(name)", version: "1.0", instructions: instructions, capabilities: .init(tools: .init(listChanged: false)))
        await server.withMethodHandler(ListTools.self) { _ in ListTools.Result(tools: tools) }
        await server.withMethodHandler(CallTool.self) { params in await call(params.name, params.arguments ?? [:]) }
        do {
            try await server.start(transport: StdioTransport())
            await server.waitUntilCompleted()
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
        return 0
    }
}
