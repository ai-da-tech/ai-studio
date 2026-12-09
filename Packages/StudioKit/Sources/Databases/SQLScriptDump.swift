import Foundation

/// SQL Server's and ClickHouse's databases dumped as SQL scripts over the page's own connection: neither has a client
/// program that writes one (their BACKUP writes on the server). Each table's definition comes first, then its rows as
/// INSERT statements — each row's literal made by the server itself, so binary, floats and dates come whole — then
/// SQL Server's indexes, foreign keys, views, procedures, functions and triggers, ClickHouse's views and dictionaries.
/// sqlcmd and clickhouse client restore the script as they restore any other.
///
/// It runs as `AIStudio sql-dump <connection file> <script>`, so the Databases page shows its output and stops it as
/// it does pg_dump's; the connection file, with the password, is readable by the user alone and deleted as it ends.
public enum SQLScriptDump {
    /// The engines dumped this way.
    public static let engines: Set<SQLConnection.Engine> = [.mssql, .clickhouse]

    /// Rows in one INSERT: SQL Server takes no more than 1000 in a VALUES list.
    static let batch = 1000

    struct Target: Codable {
        var engine: String
        var host: String
        var port: Int?
        var database: String
        var user: String
        var password: String
        var ssl: Bool?
        var authorities: String?
        var certificate: String?
        var key: String?
        var verifies: Bool

        init(_ connection: SQLConnection, database: String) {
            engine = connection.engine.rawValue
            host = connection.host
            port = connection.port
            self.database = database
            user = connection.user
            password = connection.password
            ssl = connection.ssl
            authorities = connection.tls.authorities
            certificate = connection.tls.certificate
            key = connection.tls.key
            verifies = connection.tls.verifies
        }

        var connection: SQLConnection? {
            guard let engine = SQLConnection.Engine(rawValue: engine) else { return nil }
            var connection = SQLConnection(engine: engine, host: host, port: port, database: database, user: user, password: password, ssl: ssl)
            connection.tls = .init(authorities: authorities, certificate: certificate, key: key, verifies: verifies)
            return connection
        }
    }

    /// The connection to `database`, in a file only the user can read.
    public static func writeTarget(_ connection: SQLConnection, database: String, in folder: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let file = folder.appending(path: "sql-\(UUID().uuidString).json")
        let data = try JSONEncoder().encode(Target(connection, database: database))
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return file
    }

    /// `AIStudio sql-dump <connection file> <script>`: the exit status.
    public static func run(_ arguments: [String]) async -> Int32 {
        guard arguments.count == 2 else {
            FileHandle.standardError.write(Data("usage: AIStudio sql-dump <connection file> <script>\n".utf8))
            return 2
        }
        do {
            let data = try Data(contentsOf: URL(filePath: arguments[0]))
            guard let connection = try JSONDecoder().decode(Target.self, from: data).connection else { throw SQLFailure("Not a SQL connection.") }
            try await dump(connection, to: URL(filePath: arguments[1])) { line in
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    /// `connection`'s database written into `file`, saying what it does as it goes.
    public static func dump(_ connection: SQLConnection, to file: URL, say: @escaping @Sendable (String) -> Void) async throws {
        guard engines.contains(connection.engine) else { throw SQLFailure("\(connection.engine.title) dumps with its own program.") }
        let session = SQLSession()
        try await session.connect(connection)
        guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil) else { throw CocoaError(.fileWriteNoPermission) }
        let output = try FileHandle(forWritingTo: file)
        let writer = ScriptWriter(output)
        do {
            let made = Date.now.formatted(.iso8601)
            writer.line("-- \(connection.engine.title) dump of \(connection.database) on \(connection.host), made by AI Studio \(made)")
            switch connection.engine {
            case .mssql: try await SQLServerScript(session: session, writer: writer, say: say).write()
            default: try await ClickHouseScript(session: session, writer: writer, database: connection.database, say: say).write()
            }
            try writer.flush()
            try output.close()
            await session.close()
        } catch {
            try? output.close()
            await session.close()
            throw error
        }
    }

    /// The script, written in pieces of a few hundred kilobytes.
    final class ScriptWriter: @unchecked Sendable {
        private let handle: FileHandle
        private var buffer = ""

        init(_ handle: FileHandle) { self.handle = handle }

        func line(_ text: String) {
            buffer += text
            buffer += "\n"
        }

        func flushIfLarge() throws {
            if buffer.utf8.count > 256 * 1024 { try flush() }
        }

        func flush() throws {
            try handle.write(contentsOf: Data(buffer.utf8))
            buffer = ""
        }
    }

    /// Every row of a SELECT that makes one column of row literals, `pageSize` at a time in the order given; all at
    /// once when there is no order to page by.
    static func pages(_ session: SQLSession, select: String, orderBy: String?, offset: (Int, Int) -> String,
                      _ body: ([String]) throws -> Void) async throws {
        guard let orderBy else {
            let result = try await session.query(select, maxRows: 100_000_000)
            try body(result.rows.map { $0.first.flatMap { $0 } ?? "" })
            return
        }
        var start = 0
        while true {
            try Task.checkCancellation()
            let result = try await session.query(select + " ORDER BY " + orderBy + offset(start, batch), maxRows: batch)
            let rows = result.rows.map { $0.first.flatMap { $0 } ?? "" }
            if !rows.isEmpty { try body(rows) }
            if rows.count < batch { return }
            start += batch
        }
    }

    static func text(_ value: String??) -> String { (value ?? nil) ?? "" }
}

// MARK: SQL Server

/// A SQL Server database as sqlcmd reads it: batches ended by GO.
private struct SQLServerScript {
    let session: SQLSession
    let writer: SQLScriptDump.ScriptWriter
    let say: @Sendable (String) -> Void

    struct Column {
        let name: String
        let type: String
        let declaration: String
        let insertable: Bool
    }

    struct Table {
        let id: String
        let schema: String
        let name: String
        var qualified: String { SQLServerScript.quote(schema) + "." + SQLServerScript.quote(name) }
    }

    static func quote(_ name: String) -> String { "[" + name.replacingOccurrences(of: "]", with: "]]") + "]" }
    static func literal(_ text: String) -> String { "N'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    func rows(_ sql: String) async throws -> [[String?]] {
        try await session.query(sql, maxRows: 1_000_000).rows
    }

    func go(_ statement: String) {
        writer.line(statement)
        writer.line("GO")
    }

    func write() async throws {
        go("SET NOCOUNT ON;")
        let tables = try await rows("""
            SELECT CAST(t.object_id AS varchar(20)), s.name, t.name FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
            WHERE t.is_ms_shipped = 0 ORDER BY s.name, t.name
            """).map { Table(id: SQLScriptDump.text($0[0]), schema: SQLScriptDump.text($0[1]), name: SQLScriptDump.text($0[2])) }

        let schemas = try await rows("""
            SELECT DISTINCT s.name FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.is_ms_shipped = 0 AND s.name <> 'dbo' AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF') ORDER BY s.name
            """).map { SQLScriptDump.text($0[0]) }
        if !schemas.isEmpty { writer.line("\n-- Schemas") }
        for schema in schemas {
            go("IF SCHEMA_ID(\(Self.literal(schema))) IS NULL EXEC(\(Self.literal("CREATE SCHEMA " + Self.quote(schema))));")
        }

        var columns: [String: [Column]] = [:]
        for table in tables {
            let found = try await self.columns(table)
            columns[table.id] = found
            writer.line("\n-- Table \(table.schema).\(table.name)")
            go(try await create(table, found))
        }

        for table in tables {
            try await data(table, columns[table.id] ?? [])
        }

        let indexes = try await self.indexes()
        if !indexes.isEmpty { writer.line("\n-- Indexes") }
        indexes.forEach(go)
        let keys = try await foreignKeys()
        if !keys.isEmpty { writer.line("\n-- Foreign keys") }
        keys.forEach(go)

        let modules = try await rows("""
            SELECT o.type_desc, s.name, o.name, m.definition FROM sys.sql_modules m
            JOIN sys.objects o ON o.object_id = m.object_id JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.is_ms_shipped = 0 ORDER BY o.create_date, o.object_id
            """)
        for module in modules {
            guard let definition = module[3] ?? nil else { continue }
            writer.line("\n-- \(SQLScriptDump.text(module[0]).lowercased().replacingOccurrences(of: "_", with: " ")) \(SQLScriptDump.text(module[1])).\(SQLScriptDump.text(module[2]))")
            go(definition.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        say(String(localized: "Tables: \(tables.count), indexes: \(indexes.count), foreign keys: \(keys.count), views and routines: \(modules.count)."))
    }

    func columns(_ table: Table) async throws -> [Column] {
        try await rows("""
            SELECT c.name,
              CASE WHEN ty.is_user_defined = 1 AND ty.is_assembly_type = 0 THEN TYPE_NAME(ty.system_type_id) ELSE ty.name END,
              CAST(c.max_length AS varchar(10)), CAST(c.precision AS varchar(10)), CAST(c.scale AS varchar(10)),
              CAST(c.is_nullable AS varchar(1)), CAST(ic.seed_value AS varchar(40)), CAST(ic.increment_value AS varchar(40)),
              cc.definition, CAST(cc.is_persisted AS varchar(1)), dc.definition
            FROM sys.columns c JOIN sys.types ty ON ty.user_type_id = c.user_type_id
            LEFT JOIN sys.identity_columns ic ON ic.object_id = c.object_id AND ic.column_id = c.column_id
            LEFT JOIN sys.computed_columns cc ON cc.object_id = c.object_id AND cc.column_id = c.column_id
            LEFT JOIN sys.default_constraints dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
            WHERE c.object_id = \(table.id) ORDER BY c.column_id
            """).map { row in
            let name = SQLScriptDump.text(row[0]), type = SQLScriptDump.text(row[1])
            if let computed = row[8] ?? nil {
                return Column(name: name, type: type, declaration: Self.quote(name) + " AS " + computed + (row[9] == "1" ? " PERSISTED" : ""), insertable: false)
            }
            var declaration = Self.quote(name) + " " + Self.typeName(type, length: Int(SQLScriptDump.text(row[2])) ?? 0,
                                                                     precision: SQLScriptDump.text(row[3]), scale: SQLScriptDump.text(row[4]))
            if let seed = row[6] ?? nil { declaration += " IDENTITY(\(seed), \(SQLScriptDump.text(row[7])))" }
            declaration += row[5] == "1" ? " NULL" : " NOT NULL"
            if let value = row[10] ?? nil { declaration += " DEFAULT " + value }
            return Column(name: name, type: type, declaration: declaration, insertable: !["timestamp", "rowversion"].contains(type))
        }
    }

    static func typeName(_ type: String, length: Int, precision: String, scale: String) -> String {
        switch type {
        case "varchar", "char", "varbinary", "binary": "\(type)(\(length == -1 ? "max" : String(length)))"
        case "nvarchar", "nchar": "\(type)(\(length == -1 ? "max" : String(length / 2)))"
        case "decimal", "numeric": "\(type)(\(precision), \(scale))"
        case "datetime2", "time", "datetimeoffset": "\(type)(\(scale))"
        default: quote(type)
        }
    }

    func create(_ table: Table, _ columns: [Column]) async throws -> String {
        var parts = columns.map(\.declaration)
        let keys = try await rows("""
            SELECT k.name, k.type, i.type_desc,
              STUFF((SELECT ', ' + QUOTENAME(c.name) + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE ' ASC' END
                     FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                     WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
                     ORDER BY ic.key_ordinal FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, '')
            FROM sys.key_constraints k JOIN sys.indexes i ON i.object_id = k.parent_object_id AND i.index_id = k.unique_index_id
            WHERE k.parent_object_id = \(table.id) ORDER BY k.type, k.name
            """)
        for key in keys {
            let kind = SQLScriptDump.text(key[1]) == "PK" ? "PRIMARY KEY" : "UNIQUE"
            parts.append("CONSTRAINT \(Self.quote(SQLScriptDump.text(key[0]))) \(kind) \(SQLScriptDump.text(key[2])) (\(SQLScriptDump.text(key[3])))")
        }
        for check in try await rows("SELECT name, definition FROM sys.check_constraints WHERE parent_object_id = \(table.id) ORDER BY name") {
            parts.append("CONSTRAINT \(Self.quote(SQLScriptDump.text(check[0]))) CHECK \(SQLScriptDump.text(check[1]))")
        }
        return "CREATE TABLE \(table.qualified) (\n    " + parts.joined(separator: ",\n    ") + "\n);"
    }

    /// The T-SQL that makes a column's value into the literal that inserts it, or NULL. Line breaks in text become
    /// NCHAR(10) and NCHAR(13), so every row stays on its line and none of them is ever a lone GO.
    static func literalExpression(_ column: Column) -> String {
        let name = quote(column.name)
        let expression: String
        switch column.type {
        case "char", "varchar", "text", "nchar", "nvarchar", "ntext", "xml", "sysname", "uniqueidentifier", "sql_variant":
            let escaped = "REPLACE(REPLACE(REPLACE(CAST(\(name) AS nvarchar(max)), '''', ''''''), NCHAR(13), '''+NCHAR(13)+N'''), NCHAR(10), '''+NCHAR(10)+N''')"
            expression = "'N''' + \(escaped) + ''''"
        case "binary", "varbinary", "image", "geography", "geometry", "hierarchyid":
            expression = "CONVERT(varchar(max), CAST(\(name) AS varbinary(max)), 1)"
        case "date", "datetime", "datetime2", "smalldatetime", "datetimeoffset", "time":
            expression = "'''' + CONVERT(varchar(40), \(name), 126) + ''''"
        case "float", "real":
            expression = "CONVERT(varchar(40), CAST(\(name) AS float), 3)"
        case "money", "smallmoney":
            expression = "CONVERT(varchar(40), \(name), 2)"
        default:
            expression = "CAST(\(name) AS varchar(100))"
        }
        return "ISNULL(\(expression), 'NULL')"
    }

    func data(_ table: Table, _ columns: [Column]) async throws {
        let inserted = columns.filter(\.insertable)
        guard !inserted.isEmpty else { return }
        let key = try await rows("""
            SELECT STUFF((SELECT ', ' + QUOTENAME(c.name) FROM sys.index_columns ic
                     JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                     WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
                     ORDER BY ic.key_ordinal FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, '')
            FROM sys.indexes i WHERE i.object_id = \(table.id) AND i.is_primary_key = 1
            """).first.flatMap { $0.first ?? nil }
        let identity = try await rows("SELECT 1 FROM sys.identity_columns WHERE object_id = \(table.id)").isEmpty == false
        let row = "'(' + " + inserted.map(Self.literalExpression).joined(separator: " + ', ' + ") + " + ')'"
        let head = "INSERT INTO \(table.qualified) (\(inserted.map { Self.quote($0.name) }.joined(separator: ", "))) VALUES"
        var count = 0
        writer.line("\n-- Data \(table.schema).\(table.name)")
        if identity { go("SET IDENTITY_INSERT \(table.qualified) ON;") }
        try await SQLScriptDump.pages(session, select: "SELECT \(row) FROM \(table.qualified)", orderBy: key,
                                      offset: { " OFFSET \($0) ROWS FETCH NEXT \($1) ROWS ONLY" }) { rows in
            for start in stride(from: 0, to: rows.count, by: SQLScriptDump.batch) {
                writer.line(head)
                writer.line(rows[start..<min(start + SQLScriptDump.batch, rows.count)].joined(separator: ",\n") + ";")
                writer.line("GO")
            }
            count += rows.count
            try writer.flushIfLarge()
        }
        if identity { go("SET IDENTITY_INSERT \(table.qualified) OFF;") }
        say(String(localized: "\(table.schema).\(table.name): \(count) rows"))
    }

    func indexes() async throws -> [String] {
        try await rows("""
            SELECT i.name, CAST(i.is_unique AS varchar(1)), i.type_desc, s.name, t.name, i.filter_definition,
              STUFF((SELECT ', ' + QUOTENAME(c.name) + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE ' ASC' END
                     FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                     WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
                     ORDER BY ic.key_ordinal FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, ''),
              STUFF((SELECT ', ' + QUOTENAME(c.name)
                     FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                     WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
                     ORDER BY ic.index_column_id FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, '')
            FROM sys.indexes i JOIN sys.tables t ON t.object_id = i.object_id JOIN sys.schemas s ON s.schema_id = t.schema_id
            WHERE t.is_ms_shipped = 0 AND i.type IN (1, 2) AND i.is_primary_key = 0 AND i.is_unique_constraint = 0 AND i.is_hypothetical = 0
            ORDER BY s.name, t.name, i.name
            """).map { row in
            var statement = "CREATE \(row[1] == "1" ? "UNIQUE " : "")\(SQLScriptDump.text(row[2])) INDEX \(Self.quote(SQLScriptDump.text(row[0])))"
            statement += " ON \(Self.quote(SQLScriptDump.text(row[3]))).\(Self.quote(SQLScriptDump.text(row[4]))) (\(SQLScriptDump.text(row[6])))"
            if let included = row[7] ?? nil, !included.isEmpty { statement += " INCLUDE (\(included))" }
            if let filter = row[5] ?? nil { statement += " WHERE \(filter)" }
            return statement + ";"
        }
    }

    func foreignKeys() async throws -> [String] {
        try await rows("""
            SELECT f.name, ps.name, pt.name, rs.name, rt.name,
              STUFF((SELECT ', ' + QUOTENAME(c.name) FROM sys.foreign_key_columns k
                     JOIN sys.columns c ON c.object_id = k.parent_object_id AND c.column_id = k.parent_column_id
                     WHERE k.constraint_object_id = f.object_id ORDER BY k.constraint_column_id FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, ''),
              STUFF((SELECT ', ' + QUOTENAME(c.name) FROM sys.foreign_key_columns k
                     JOIN sys.columns c ON c.object_id = k.referenced_object_id AND c.column_id = k.referenced_column_id
                     WHERE k.constraint_object_id = f.object_id ORDER BY k.constraint_column_id FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, ''),
              f.delete_referential_action_desc, f.update_referential_action_desc
            FROM sys.foreign_keys f
            JOIN sys.tables pt ON pt.object_id = f.parent_object_id JOIN sys.schemas ps ON ps.schema_id = pt.schema_id
            JOIN sys.tables rt ON rt.object_id = f.referenced_object_id JOIN sys.schemas rs ON rs.schema_id = rt.schema_id
            WHERE pt.is_ms_shipped = 0 ORDER BY ps.name, pt.name, f.name
            """).map { row in
            let action = { (value: String??) in SQLScriptDump.text(value).replacingOccurrences(of: "_", with: " ") }
            return "ALTER TABLE \(Self.quote(SQLScriptDump.text(row[1]))).\(Self.quote(SQLScriptDump.text(row[2])))"
                + " ADD CONSTRAINT \(Self.quote(SQLScriptDump.text(row[0]))) FOREIGN KEY (\(SQLScriptDump.text(row[5])))"
                + " REFERENCES \(Self.quote(SQLScriptDump.text(row[3]))).\(Self.quote(SQLScriptDump.text(row[4]))) (\(SQLScriptDump.text(row[6])))"
                + " ON DELETE \(action(row[7])) ON UPDATE \(action(row[8]));"
        }
    }
}

// MARK: ClickHouse

/// A ClickHouse database as clickhouse client reads it with --multiquery: statements ended by semicolons, the
/// database's name left out of each CREATE so the script restores under any name.
private struct ClickHouseScript {
    let session: SQLSession
    let writer: SQLScriptDump.ScriptWriter
    let database: String
    let say: @Sendable (String) -> Void

    static func quote(_ name: String) -> String { "`" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "`", with: "\\`") + "`" }

    /// Engines whose rows are their own and can be read back.
    static func holdsData(_ engine: String) -> Bool {
        engine.hasSuffix("MergeTree") || ["Log", "TinyLog", "StripeLog", "Memory"].contains(engine)
    }

    /// Views and dictionaries come after the tables they read.
    static func comesLate(_ engine: String) -> Bool {
        ["View", "MaterializedView", "LiveView", "WindowView", "Dictionary"].contains(engine)
    }

    /// `CREATE TABLE db.t …` as `CREATE TABLE t …`.
    func unqualified(_ statement: String) -> String {
        for prefix in [Self.quote(database) + ".", database + "."] {
            guard let range = statement.range(of: prefix) else { continue }
            let head = statement[..<range.lowerBound]
            if head.hasPrefix("CREATE "), !head.contains("(") { return String(head) + statement[range.upperBound...] }
        }
        return statement
    }

    func write() async throws {
        let literal = SQLSession.clickHouseLiteral(database)
        let objects = try await session.query("""
            SELECT name, engine, create_table_query, sorting_key FROM system.tables
            WHERE database = \(literal) AND NOT is_temporary AND NOT startsWith(name, '.inner') ORDER BY name
            """, maxRows: 100_000).rows.map { (name: SQLScriptDump.text($0[0]), engine: SQLScriptDump.text($0[1]),
                                              create: SQLScriptDump.text($0[2]), key: SQLScriptDump.text($0[3])) }
        let ordered = objects.filter { !Self.comesLate($0.engine) } + objects.filter { Self.comesLate($0.engine) }
        for object in ordered {
            writer.line("\n-- \(object.engine) \(object.name)")
            writer.line(unqualified(object.create) + ";")
            guard Self.holdsData(object.engine) else { continue }
            let names = try await session.query("""
                SELECT name FROM system.columns WHERE database = \(literal) AND table = \(SQLSession.clickHouseLiteral(object.name))
                AND default_kind NOT IN ('MATERIALIZED', 'ALIAS', 'EPHEMERAL') ORDER BY position
                """, maxRows: 10_000).rows.map { Self.quote(SQLScriptDump.text($0.first ?? nil)) }
            let head = "INSERT INTO \(Self.quote(object.name)) (\(names.joined(separator: ", "))) VALUES"
            var count = 0
            // formatRow ends each row with a line break; formatRowNoNewline cuts Values' closing parenthesis.
            try await SQLScriptDump.pages(session, select: "SELECT formatRow('Values', *) FROM \(Self.quote(database)).\(Self.quote(object.name))",
                                          orderBy: object.key.isEmpty ? nil : object.key,
                                          offset: { " LIMIT \($1) OFFSET \($0)" }) { rows in
                for start in stride(from: 0, to: rows.count, by: SQLScriptDump.batch) {
                    writer.line(head)
                    writer.line(rows[start..<min(start + SQLScriptDump.batch, rows.count)]
                        .map { $0.trimmingCharacters(in: .newlines) }.joined(separator: ",\n") + ";")
                }
                count += rows.count
                try writer.flushIfLarge()
            }
            say(String(localized: "\(object.name): \(count) rows"))
        }
        say(String(localized: "Tables, views and dictionaries: \(objects.count)."))
    }
}
