import Foundation
import Testing
@testable import Databases

@Test func redisClusterNodesGroupReplicasUnderTheirMasters() {
    let text = """
        07c3 10.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5460
        67ed 10.0.0.2:6379@16379 master - 0 1 2 connected 5461-10922
        292f 10.0.0.3:6379@16379 master,fail - 0 1 3 disconnected 10923-16383
        6ec2 10.0.0.4:6379@16379 slave 07c3 0 1 1 connected
        824f 10.0.0.5:6379@16379 slave 67ed 0 1 2 connected
        """
    let nodes = RedisSession.clusterNodes(text)
    #expect(nodes.map(\.name) == ["10.0.0.1:6379", "10.0.0.3:6379", "10.0.0.2:6379"] || nodes.map(\.name) == ["10.0.0.1:6379", "10.0.0.2:6379", "10.0.0.3:6379"])
    let first = nodes.first { $0.name == "10.0.0.1:6379" }
    #expect(first?.children.map(\.name) == ["10.0.0.4:6379"])
    #expect(first?.details.contains("this server") == true)
    #expect(nodes.first { $0.name == "10.0.0.3:6379" }?.health == .bad)
}

@Test func redisKeyspaceAndClientsAreRead() {
    let info = "# Keyspace\r\ndb0:keys=200,expires=3,avg_ttl=1200\r\ndb3:keys=1,expires=0,avg_ttl=0\r\n"
    #expect(RedisSession.keyspace(info) == [.init(name: "db0", keys: 200, expires: 3, averageTTL: 1200), .init(name: "db3", keys: 1, expires: 0, averageTTL: 0)])
    let clients = RedisSession.clients("id=3 addr=127.0.0.1:5000 name= age=10 idle=0 flags=N db=0 cmd=blpop\nid=4 addr=127.0.0.1:5001 name=app cmd=NULL\n")
    #expect(clients.map { $0["cmd"] } == ["blpop", "NULL"])
    #expect(clients[0]["name"] == "")
}

/// Each test server's Overview, read as the page reads it: `STUDIO_OVERVIEW_LIVE=1` with the test databases up
/// (scripts/test-databases).
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil))
func overviewsReadEveryTestServer() async throws {
    let servers: [SQLConnection] = [
        SQLConnection(engine: .postgres, host: "127.0.0.1", port: 15432, database: "shop", user: "studio", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13306, user: "studio", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13307, user: "studio", password: "studio"),
        SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, user: "sa", password: "Studio-Pass-1"),
        SQLConnection(engine: .clickhouse, host: "127.0.0.1", port: 18123, user: "studio", password: "studio", ssl: false),
    ]
    for server in servers {
        let session = SQLSession()
        try await session.connect(server)
        // A statement that runs a while from another connection, for "Running now".
        let sleeper = SQLSession()
        try await sleeper.connect(server)
        let sleep = switch server.engine {
        case .postgres: "SELECT pg_sleep(2)"
        case .mssql: "WAITFOR DELAY '00:00:02'"
        case .clickhouse: "SELECT sleep(2)"
        default: "SELECT SLEEP(2)"
        }
        let sleeping = Task { _ = try? await sleeper.query(sleep, maxRows: 1) }
        try await Task.sleep(for: .milliseconds(700))
        let overview = try await session.overview()
        let started = Date.now
        if let operation = overview.operations?.rows.first(where: { $0.text.lowercased().contains("sleep") || $0.text.lowercased().contains("waitfor") }) {
            try await session.cancelOperation(operation.id)
        }
        _ = await sleeping.value
        print("  cancelled after \(Date.now.timeIntervalSince(started)) s")
        await sleeper.close()
        #expect(overview.operations?.rows.contains { $0.text.lowercased().contains("sleep") || $0.text.lowercased().contains("waitfor") } == true, "\(overview.title)")
        print("— \(overview.title)")
        for metric in overview.metrics { print("  \(metric.id) \(metric.value) \(metric.detail ?? "")") }
        for node in overview.nodes { print("  node \(node.role) \(node.name) \(node.details)") }
        print("  running \(overview.operations?.rows.count ?? -1); tables \(overview.tables.map { "\($0.title) \($0.rows.count)" }); notes \(overview.notes)")
        #expect(overview.metrics.contains { $0.id == "conn.current" }, "\(overview.title)")
        #expect(overview.operations != nil, "\(overview.title)")
        await session.close()
    }
    let redis = RedisSession()
    try await redis.connect(SQLConnection(engine: .redis, host: "127.0.0.1", port: 16379))
    let overview = try await redis.overview()
    print("— \(overview.title)")
    for metric in overview.metrics { print("  \(metric.id) \(metric.value) \(metric.detail ?? "")") }
    print("  running \(overview.operations?.rows.count ?? -1); tables \(overview.tables.map { "\($0.title) \($0.rows.count)" }); notes \(overview.notes)")
    #expect(overview.metrics.contains { $0.id == "mem.used" })
    #expect(overview.tables.contains { $0.title == "Databases" })
    await redis.close()
}

/// Each test server's largest table's structure, as the Structure page reads it: `STUDIO_OVERVIEW_LIVE=1`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil))
func structuresReadEveryTestServer() async throws {
    let servers: [SQLConnection] = [
        SQLConnection(engine: .postgres, host: "127.0.0.1", port: 15432, database: "shop", user: "studio", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13306, user: "studio", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13307, user: "studio", password: "studio"),
        SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, user: "sa", password: "Studio-Pass-1"),
        SQLConnection(engine: .clickhouse, host: "127.0.0.1", port: 18123, user: "studio", password: "studio", ssl: false),
    ]
    for server in servers {
        let session = SQLSession()
        try await session.connect(server)
        let overview = try await session.overview()
        let tree = try await session.tree()
        let found = try #require(tree.lazy.compactMap { schema in schema.objects.first { $0.kind == .table }.map { (schema.schema, $0.name) } }.first,
                                 "\(overview.title) has no tables")
        let (schema, table) = found
        let structure = try await session.structure(schema, table)
        print("\(overview.title) \(schema).\(table): rows \(structure.rows.map(String.init) ?? "-") data \(structure.dataBytes.map(String.init) ?? "-") indexes \(structure.indexBytes.map(String.init) ?? "-") since \(structure.usageSince.map { "\($0)" } ?? "-") problem \(structure.statsError ?? "-")")
        for index in structure.indexes {
            print("   \(index.name) [\(index.kind ?? "-")] \(index.columns) size \(index.size.map(String.init) ?? "-") scans \(index.scans.map(String.init) ?? "-") valid \(index.valid.map { "\($0)" } ?? "-")")
        }
        #expect(!structure.columns.isEmpty, "\(overview.title)")
        #expect(structure.dataBytes != nil || structure.rows != nil, "\(overview.title)")
        await session.close()
    }
}
