import Foundation
import Testing
@testable import Databases

@Test func sqlToolsGetTheirPasswordFromAFileOnly() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "sql-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let postgres = SQLConnection(engine: .postgres, host: "db", port: 5433, user: "app:1", password: "p:w\\d")
    let passfile = try SQLCommandLine.writeSecrets(postgres, in: folder)
    #expect(try String(contentsOf: passfile, encoding: .utf8) == "*:*:*:app\\:1:p\\:w\\\\d\n")
    #expect((try FileManager.default.attributesOfItem(atPath: passfile.path(percentEncoded: false))[.posixPermissions] as? Int) == 0o600)

    let dump = SQLCommandLine.dump("/bin/pg_dump", postgres, secrets: passfile, database: "shop", to: URL(filePath: "/tmp/shop.dump"))
    #expect(dump.environment["PGPASSFILE"] == passfile.path(percentEncoded: false))
    #expect(dump.arguments.contains("--format=custom") && dump.arguments.contains("--dbname=shop") && dump.arguments.contains("--no-password"))
    #expect(!dump.arguments.contains { $0.contains("p:w") })

    let mysql = SQLConnection(engine: .mysql, host: "db", port: 3307, user: "root", password: "a \"b\" #c")
    let options = try SQLCommandLine.writeSecrets(mysql, in: folder)
    #expect(try String(contentsOf: options, encoding: .utf8) == "[client]\nuser=\"root\"\npassword=\"a \\\"b\\\" #c\"\n")
    let restore = SQLCommandLine.restore("/bin/mysql", mysql, secrets: options, database: "copy", from: URL(filePath: "/tmp/shop.sql.gz"))
    #expect(restore.arguments[4] == "--defaults-extra-file=" + options.path(percentEncoded: false))
    #expect(restore.arguments.last == "copy")
    #expect(restore.arguments[1].contains("gunzip -c"))

    let mssql = SQLConnection(engine: .mssql, host: "db", port: 1433, user: "sa", password: "secret")
    let restoreMSSQL = SQLCommandLine.restore("/bin/sqlcmd", mssql, secrets: try SQLCommandLine.writeSecrets(mssql, in: folder), database: "shop", from: URL(filePath: "/tmp/a.sql"))
    #expect(restoreMSSQL.arguments[1].contains("SQLCMDPASSWORD"))
    #expect(Array(restoreMSSQL.arguments.suffix(2)) == ["-i", "/tmp/a.sql"])
    #expect(!restoreMSSQL.arguments.contains("secret"))
}

@Test func postgresArchivesAreToldFromSQL() throws {
    let folder = FileManager.default.temporaryDirectory
    let archive = folder.appending(path: "a-\(UUID().uuidString).bin"), sql = folder.appending(path: "b-\(UUID().uuidString).bin")
    try Data("PGDMP\u{1}".utf8).write(to: archive)
    try Data("CREATE TABLE t (id int);".utf8).write(to: sql)
    defer { try? FileManager.default.removeItem(at: archive); try? FileManager.default.removeItem(at: sql) }
    #expect(SQLCommandLine.isPostgresArchive(archive))
    #expect(!SQLCommandLine.isPostgresArchive(sql))
    #expect(SQLCommandLine.find(.psql, path: "/nowhere", isExecutable: { $0 == "/opt/homebrew/opt/libpq/bin/psql" }) == "/opt/homebrew/opt/libpq/bin/psql")
}

/// A SQL file restored with sqlcmd into a scratch database of the test SQL Server, gzipped and not:
/// `STUDIO_OVERVIEW_LIVE=1` with the test databases up and sqlcmd installed.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil && SQLCommandLine.find(.sqlcmd) != nil))
func sqlcmdRestoresAScript() async throws {
    let connection = SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, user: "sa", password: "Studio-Pass-1")
    let session = SQLSession()
    try await session.connect(connection)
    let scratch = "ai_studio_restore_\(UUID().uuidString.prefix(6).lowercased())"
    _ = try await session.query("CREATE DATABASE \(scratch)", maxRows: 0)
    defer { Task { _ = try? await session.query("DROP DATABASE \(scratch)", maxRows: 0) } }
    let folder = FileManager.default.temporaryDirectory.appending(path: "sql-restore-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appending(path: "a.sql")
    try "CREATE TABLE people (id int PRIMARY KEY, name nvarchar(50));\nGO\nINSERT INTO people VALUES (1, N'Ann'), (2, N'Bob');\nGO\n".write(to: script, atomically: true, encoding: .utf8)
    let zipped = folder.appending(path: "b.sql.gz")
    try "INSERT INTO people VALUES (3, N'Cid');\nGO\n".write(to: folder.appending(path: "b.sql"), atomically: true, encoding: .utf8)
    let gzip = Process()
    gzip.executableURL = URL(filePath: "/usr/bin/gzip")
    gzip.arguments = [folder.appending(path: "b.sql").path(percentEncoded: false)]
    try gzip.run()
    gzip.waitUntilExit()
    for file in [script, zipped] {
        let secrets = try SQLCommandLine.writeSecrets(connection, in: folder)
        let launch = SQLCommandLine.restore(SQLCommandLine.find(.sqlcmd)!, connection, secrets: secrets, database: scratch, from: file)
        let process = Process()
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(text)")
        #expect(text.contains("[done]"))
        #expect(!FileManager.default.fileExists(atPath: secrets.path(percentEncoded: false)))
    }
    #expect(try await session.query("SELECT count(*) FROM \(scratch).dbo.people", maxRows: 1).rows == [["3"]])
}

/// A database dumped and restored into a scratch one with the engine's own programs, the passwords only in their
/// files: `STUDIO_OVERVIEW_LIVE=1` with the test databases up and the clients installed.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil),
      arguments: [SQLConnection(engine: .postgres, host: "127.0.0.1", port: 15432, database: "shop", user: "studio", password: "studio"),
                  SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13306, database: "shop", user: "root", password: "studio")])
func dumpsGoAndComeBack(_ connection: SQLConnection) async throws {
    guard case .success(let dumper) = SQLCommandLine.dumper(for: connection.engine) else { Issue.record("no dump program"); return }
    let folder = FileManager.default.temporaryDirectory.appending(path: "sql-dump-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func run(_ launch: SQLCommandLine.Launch) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(text)")
        return text
    }
    let session = SQLSession()
    try await session.connect(connection)
    let scratch = "ai_studio_test_\(UUID().uuidString.prefix(6).lowercased())"
    // MySQL's test user may make databases under any name; PostgreSQL's owns the server.
    _ = try await session.query("CREATE DATABASE \(scratch)", maxRows: 0)
    for name in connection.engine == .postgres ? ["shop.dump", "shop.sql"] : ["shop.sql"] {
        let file = folder.appending(path: name)
        let secrets = try SQLCommandLine.writeSecrets(connection, in: folder)
        _ = try run(SQLCommandLine.dump(dumper, connection, secrets: secrets, database: "shop", to: file))
        #expect(!FileManager.default.fileExists(atPath: secrets.path(percentEncoded: false)))
        guard case .success(let restorer) = SQLCommandLine.restorer(for: connection.engine, file: file) else { Issue.record("no restore program"); return }
        let target = name == "shop.sql" && connection.engine == .postgres ? scratch + "_sql" : scratch
        if target != scratch { _ = try await session.query("CREATE DATABASE \(target)", maxRows: 0) }
        _ = try run(SQLCommandLine.restore(restorer, connection, secrets: try SQLCommandLine.writeSecrets(connection, in: folder), database: target, from: file))
        var copy = connection
        copy.database = target
        let check = SQLSession()
        try await check.connect(copy)
        let original = try await session.query("SELECT count(*) FROM orders", maxRows: 1).rows
        let restored = try await check.query("SELECT count(*) FROM orders", maxRows: 1).rows
        #expect(original == restored, "\(name)")
        await check.close()
        if target != scratch { _ = try await session.query("DROP DATABASE \(target)", maxRows: 0) }
    }
    _ = try await session.query("DROP DATABASE \(scratch)", maxRows: 0)
    await session.close()
}

/// SQL Server's and ClickHouse's databases written as scripts by AI Studio and restored into scratch ones, with
/// values a careless dump loses — quotes, line breaks, a lone GO, bytes, floats, money, dates, identities — and the
/// indexes, keys and views around them: `STUDIO_OVERVIEW_LIVE=1` with the test databases up (and sqlcmd).
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil && SQLCommandLine.find(.sqlcmd) != nil))
func sqlServerScriptDumpComesBack() async throws {
    let server = SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, user: "sa", password: "Studio-Pass-1")
    let session = SQLSession()
    try await session.connect(server)
    let tag = UUID().uuidString.prefix(6).lowercased()
    let source = "ai_studio_src_\(tag)", target = "ai_studio_dst_\(tag)"
    _ = try await session.query("CREATE DATABASE \(source)", maxRows: 0)
    _ = try await session.query("CREATE DATABASE \(target)", maxRows: 0)
    let folder = FileManager.default.temporaryDirectory.appending(path: "sql-script-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    var connection = server
    connection.database = source
    let made = SQLSession()
    try await made.connect(connection)
    for statement in [
        "CREATE SCHEMA sales",
        "CREATE TABLE sales.people (id int IDENTITY(5, 2) PRIMARY KEY, name nvarchar(100) NOT NULL DEFAULT N'?', note nvarchar(max), photo varbinary(max), score float, paid money, born datetimeoffset(7), seen datetime2(3), full_name AS (name + N'!'), CONSTRAINT score_positive CHECK (score >= 0))",
        "CREATE TABLE sales.visits (id int PRIMARY KEY, person int NOT NULL REFERENCES sales.people(id) ON DELETE CASCADE, at date)",
        "CREATE INDEX visits_at ON sales.visits (at DESC) INCLUDE (person) WHERE at IS NOT NULL",
        "INSERT INTO sales.people (name, note, photo, score, paid, born, seen) VALUES (N'O''Brien', N'line one' + NCHAR(10) + N'GO' + NCHAR(13) + NCHAR(10) + N'Привет', 0x00FF10, 0.1, 12.3456, '2020-01-02T03:04:05.1234567+03:00', '2021-02-03T04:05:06.789'), (N'Null', NULL, NULL, NULL, NULL, NULL, NULL)",
        "INSERT INTO sales.visits VALUES (1, 5, '2024-05-06'), (2, 7, NULL)",
        "CREATE VIEW sales.named AS SELECT id, full_name FROM sales.people",
    ] { _ = try await made.query(statement, maxRows: 0) }
    await made.close()

    let script = folder.appending(path: "dump.sql")
    try await SQLScriptDump.dump(connection, to: script) { _ in }
    let secrets = try SQLCommandLine.writeSecrets(server, in: folder)
    let launch = SQLCommandLine.restore(SQLCommandLine.find(.sqlcmd)!, server, secrets: secrets, database: target, from: script)
    let process = Process()
    process.executableURL = URL(filePath: launch.executable)
    process.arguments = launch.arguments
    process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let written = try String(contentsOf: script, encoding: .utf8)
    #expect(process.terminationStatus == 0, "\(text)\n\(written)")

    let read = "SELECT id, name, note, CONVERT(varchar(max), photo, 1), CONVERT(varchar(40), score, 3), CONVERT(varchar(40), paid, 2), CONVERT(varchar(40), born, 126), CONVERT(varchar(40), seen, 126), full_name FROM %@.sales.people ORDER BY id"
    let original = try await session.query(read.replacingOccurrences(of: "%@", with: source), maxRows: 10).rows
    let restored = try await session.query(read.replacingOccurrences(of: "%@", with: target), maxRows: 10).rows
    #expect(original == restored)
    #expect(original.count == 2)
    #expect(try await session.query("SELECT count(*) FROM \(target).sales.named", maxRows: 1).rows == [["2"]])
    let kept = try await session.query("SELECT (SELECT count(*) FROM \(target).sys.foreign_keys), (SELECT count(*) FROM \(target).sys.indexes WHERE name = 'visits_at'), (SELECT count(*) FROM \(target).sys.check_constraints)", maxRows: 1).rows
    #expect(kept == [["1", "1", "1"]])
    // A new row's identity goes on from where the original's was.
    _ = try await session.query("INSERT INTO \(target).sales.people (name) VALUES (N'next')", maxRows: 0)
    #expect(try await session.query("SELECT max(id) FROM \(target).sales.people", maxRows: 1).rows == [["9"]])

    for database in [source, target] {
        _ = try await session.query("ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", maxRows: 0)
        _ = try await session.query("DROP DATABASE \(database)", maxRows: 0)
    }
    await session.close()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_OVERVIEW_LIVE"] != nil))
func clickHouseScriptDumpComesBack() async throws {
    let server = SQLConnection(engine: .clickhouse, host: "127.0.0.1", port: 18123, database: "shop", user: "studio", password: "studio", ssl: false)
    let session = SQLSession()
    try await session.connect(server)
    let tag = UUID().uuidString.prefix(6).lowercased()
    let source = "ai_studio_src_\(tag)", target = "ai_studio_dst_\(tag)"
    for statement in [
        "CREATE DATABASE \(source)", "CREATE DATABASE \(target)",
        "CREATE TABLE \(source).things (id UInt32, name String, tags Array(String), maybe Nullable(Float64), at DateTime64(3, 'UTC'), attributes Map(String, UInt8), doubled UInt64 MATERIALIZED id * 2) ENGINE = MergeTree ORDER BY id",
        "CREATE TABLE \(source).log (line String) ENGINE = Memory",
        "INSERT INTO \(source).things (id, name, tags, maybe, at, attributes) VALUES (1, 'it''s a \\\\ back\\nslash', ['a', 'b''c'], NULL, '2024-01-02 03:04:05.678', {'k': 1}), (2, 'Привет', [], 0.1, '2025-01-01 00:00:00', {})",
        "INSERT INTO \(source).log VALUES ('one'), ('two')",
        "CREATE VIEW \(source).named AS SELECT id, name FROM \(source).things",
    ] { _ = try await session.query(statement, maxRows: 0) }

    var connection = server
    connection.database = source
    let folder = FileManager.default.temporaryDirectory.appending(path: "sql-script-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appending(path: "dump.sql")
    try await SQLScriptDump.dump(connection, to: script) { _ in }

    // As clickhouse client --multiquery reads it: statements ended by a semicolon at the end of a line.
    var restore = connection
    restore.database = target
    let restored = SQLSession()
    try await restored.connect(restore)
    var statement = ""
    for line in try String(contentsOf: script, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false) {
        if statement.isEmpty, line.hasPrefix("--") || line.isEmpty { continue }
        statement += line + "\n"
        if line.hasSuffix(";") {
            _ = try await restored.query(statement, maxRows: 0)
            statement = ""
        }
    }
    await restored.close()

    let read = "SELECT id, name, tags, maybe, at, attributes, doubled FROM %@.things ORDER BY id"
    let original = try await session.query(read.replacingOccurrences(of: "%@", with: source), maxRows: 10).rows
    #expect(original.count == 2)
    #expect(try await session.query(read.replacingOccurrences(of: "%@", with: target), maxRows: 10).rows == original)
    #expect(try await session.query("SELECT count() FROM \(target).log", maxRows: 1).rows == [["2"]])
    #expect(try await session.query("SELECT count() FROM \(target).named", maxRows: 1).rows == [["2"]])
    for database in [source, target] { _ = try await session.query("DROP DATABASE \(database)", maxRows: 0) }
    await session.close()
}
