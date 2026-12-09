import Foundation
import Testing
@testable import Databases

@Suite struct SQLReplicationTests {
    @Test func statementsFollowTheEngine() {
        let postgres = SQLReplicationStatements(.postgres)
        #expect(postgres.createSlot("orders_out", logical: true) == "SELECT pg_create_logical_replication_slot('orders_out', 'pgoutput')")
        #expect(postgres.createSlot("standby2", logical: false) == "SELECT pg_create_physical_replication_slot('standby2', true)")
        #expect(postgres.synchronousStandbys(" ") == ["ALTER SYSTEM RESET synchronous_standby_names", "SELECT pg_reload_conf()"])
        #expect(postgres.synchronousStandbys("FIRST 1 (a, b)").first == "ALTER SYSTEM SET synchronous_standby_names = 'FIRST 1 (a, b)'")
        #expect(postgres.subscription("Orders", enabled: false) == "ALTER SUBSCRIPTION \"Orders\" DISABLE")

        let mysql = SQLReplicationStatements(.mysql)
        #expect(mysql.replica(start: false, .sql) == "STOP REPLICA SQL_THREAD")
        #expect(mysql.replica(start: true, channel: "eu") == "START REPLICA FOR CHANNEL 'eu'")
        #expect(mysql.changeSource(host: "db1", port: 3306, user: "repl", password: "p'w", autoPosition: true)
                == "CHANGE REPLICATION SOURCE TO SOURCE_HOST = 'db1', SOURCE_PORT = 3306, SOURCE_USER = 'repl', SOURCE_PASSWORD = 'p''w', SOURCE_AUTO_POSITION = 1, GET_SOURCE_PUBLIC_KEY = 1")
        #expect(mysql.forget() == "RESET REPLICA ALL")
        #expect(mysql.readOnly(true, superReadOnly: true) == "SET GLOBAL super_read_only = ON")

        let mariadb = SQLReplicationStatements(.mariadb)
        #expect(mariadb.replica(start: true, .io, channel: "eu") == "START REPLICA 'eu' IO_THREAD")
        #expect(mariadb.changeSource(host: "db1", port: 3306, user: "repl", password: "x", autoPosition: true)
                == "CHANGE MASTER TO MASTER_HOST = 'db1', MASTER_PORT = 3306, MASTER_USER = 'repl', MASTER_PASSWORD = 'x', MASTER_USE_GTID = slave_pos")
        #expect(mariadb.forget(channel: "eu") == "RESET REPLICA 'eu' ALL")

        let sqlserver = SQLReplicationStatements(.sqlserver)
        #expect(sqlserver.failover("ag]1") == "ALTER AVAILABILITY GROUP [ag]]1] FAILOVER")
        #expect(sqlserver.availabilityMode("ag1", replica: "sql-2", synchronous: true)
                == ["ALTER AVAILABILITY GROUP [ag1] MODIFY REPLICA ON N'sql-2' WITH (AVAILABILITY_MODE = SYNCHRONOUS_COMMIT)"])
        // An asynchronous replica fails over by hand only: that is set first.
        #expect(sqlserver.availabilityMode("ag1", replica: "sql-2", synchronous: false)
                == ["ALTER AVAILABILITY GROUP [ag1] MODIFY REPLICA ON N'sql-2' WITH (FAILOVER_MODE = MANUAL)",
                    "ALTER AVAILABILITY GROUP [ag1] MODIFY REPLICA ON N'sql-2' WITH (AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT)"])
        #expect(sqlserver.dataMovement("shop", suspend: true) == "ALTER DATABASE [shop] SET HADR SUSPEND")

        let clickhouse = SQLReplicationStatements(.clickhouse)
        #expect(clickhouse.replica(.sync, "shop", "page`views") == "SYSTEM SYNC REPLICA `shop`.`page``views`")
        #expect(clickhouse.replica(.stopQueue, "shop", "t") == "SYSTEM STOP REPLICATION QUEUES `shop`.`t`")
    }
}

/// SQL Server's Always On read on the test server (scripts/test-databases), where it is off: `STUDIO_REPLICATION_LIVE=mssql`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REPLICATION_LIVE"] == "mssql"))
func alwaysOnIsReadWhereItIsOff() async throws {
    let session = SQLSession()
    try await session.connect(SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, database: "shop", user: "sa", password: "Studio-Pass-1"))
    let replication = try await session.replication()
    #expect(replication.engine == .sqlserver)
    #expect(!replication.hadrEnabled && replication.groups.isEmpty)
    #expect(replication.setting("@@SERVERNAME")?.isEmpty == false)
    await session.close()
}

/// Replication read and changed on the test pairs (scripts/test-databases: pg-primary/pg-standby, mysql-source/mysql-replica):
/// `STUDIO_REPLICATION_LIVE=1`. Nothing is promoted or forgotten; what is stopped or paused is started again.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REPLICATION_LIVE"] == "1"))
func replicationIsReadAndSteered() async throws {
    func connect(_ engine: SQLConnection.Engine, _ port: Int) async throws -> SQLSession {
        let session = SQLSession()
        try await session.connect(SQLConnection(engine: engine, host: "127.0.0.1", port: port, database: engine == .postgres ? "shop" : "",
                                                user: engine == .postgres ? "studio" : "root", password: "studio"))
        return session
    }
    func eventually(_ check: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<20 {
            if try await check() { return true }
            try await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    let primary = try await connect(.postgres, 15433)
    let statements = try await primary.replicationStatements()
    var state = try await primary.replication()
    #expect(!state.isStandby && !state.position.isEmpty)
    #expect(state.standbys.first?.state == "streaming", "\(state.standbys)")
    #expect(state.slots.first { $0.name == "standby1" }?.active == true)
    #expect(state.setting("wal_level") == "logical")
    try await primary.change([statements.createSlot("ai_studio_test", logical: true)])
    #expect(try await primary.replication().slots.first { $0.name == "ai_studio_test" }?.plugin == "pgoutput")
    try await primary.change([statements.dropSlot("ai_studio_test")])
    try await primary.change(statements.synchronousStandbys("ai_studio_none"))
    #expect(try await eventually { try await primary.replication().setting("synchronous_standby_names") == "ai_studio_none" })
    try await primary.change(statements.synchronousStandbys(""))
    #expect(try await eventually { try await primary.replication().setting("synchronous_standby_names") == "" })

    let standby = try await connect(.postgres, 15434)
    state = try await standby.replication()
    #expect(state.isStandby && state.receiver?.status == "streaming", "\(String(describing: state.receiver))")
    #expect(state.receiver?.slot == "standby1")
    try await standby.change([statements.pauseReplay])
    #expect(try await eventually { try await standby.replication().receiver?.paused == true })
    try await standby.change([statements.resumeReplay])
    #expect(try await eventually { try await standby.replication().receiver?.paused == false })
    await primary.close()
    await standby.close()

    let source = try await connect(.mysql, 13308)
    state = try await source.replication()
    #expect(state.engine == .mysql && !state.position.isEmpty && !state.binaryLogs.isEmpty)
    #expect(state.replicas.map(\.host) == ["mysql-replica:3306"], "\(state.replicas)")
    #expect(state.channels.isEmpty && !state.executedGTIDs.isEmpty)
    let replica = try await connect(.mysql, 13309)
    let mysql = try await replica.replicationStatements()
    state = try await replica.replication()
    #expect(state.readOnly && state.channels.first?.running == true, "\(state.channels)")
    #expect(state.errantGTIDs?.hasPrefix(state.setting("server_uuid") ?? "-") == true)
    #expect(state.channels.first?.source == "mysql-source:3306" && state.channels.first?.autoPosition == true)
    try await replica.change([mysql.replica(start: false, .sql)])
    #expect(try await replica.replication().channels.first.map { $0.sql == "No" && $0.io == "Yes" } == true)
    try await replica.change([mysql.replica(start: true, .sql)])
    #expect(try await eventually { try await replica.replication().channels.first?.running == true })
    await source.close()
    await replica.close()

    // MariaDB's names and statements, on the standalone test MariaDB when it runs.
    if let mariadb = try? await connect(.mysql, 13307) {
        state = try await mariadb.replication()
        #expect(state.engine == .mariadb && state.channels.isEmpty && state.superReadOnly == nil)
        // Its binary log is off there, so it has no position and no logs.
        #expect(state.setting("gtid_domain_id") != nil && state.setting("log_bin") == "OFF" && state.position.isEmpty && state.binaryLogs.isEmpty)
        await mariadb.close()
    }
}

/// ClickHouse's replicated table read and steered on the test replicas (`up.sh clickhouse-cluster`):
/// `STUDIO_REPLICATION_LIVE=clickhouse`. Fetches are stopped and started again, then the replica synced.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_REPLICATION_LIVE"] == "clickhouse"))
func clickHouseReplicasAreReadAndSteered() async throws {
    let session = SQLSession()
    try await session.connect(SQLConnection(engine: .clickhouse, host: "127.0.0.1", port: 18125, database: "shop", user: "studio", password: "studio", ssl: false))
    let statements = try await session.replicationStatements()
    let replication = try await session.replication()
    #expect(replication.engine == .clickhouse)
    #expect(replication.keeper.hasPrefix("ch-r1"), "\(replication.keeper)")
    let table = try #require(replication.replicatedTables.first { $0.id == "shop.page_views" })
    #expect(table.replica == "r2" && table.total == 2 && table.active == 2 && !table.isReadonly)
    #expect(replication.clusters.filter { $0.cluster == "replicated" }.map(\.host) == ["ch-r1", "ch-r2"])
    try await session.change([statements.replica(.stopFetches, "shop", "page_views"), statements.replica(.startFetches, "shop", "page_views"),
                              statements.replica(.sync, "shop", "page_views")])
    #expect(try await session.replication().replicatedTables.first { $0.id == "shop.page_views" }?.queue == 0)
    await session.close()
}
