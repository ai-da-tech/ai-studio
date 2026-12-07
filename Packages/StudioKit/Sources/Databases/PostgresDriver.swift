import CryptoKit
import Foundation

/// PostgreSQL over its own protocol (version 3): TLS asked for first when the connection wants it, the password sent
/// as the server asks (SCRAM-SHA-256, MD5 or clear), statements through the extended protocol with a row limit, several
/// statements at once through the simple one, and a running statement cancelled as psql's ^C does.
actor PostgresDriver: SQLDriver {
    private var socket: DBSocket?
    private var connection: SQLConnection?
    private var backend: (pid: Int32, secret: Int32)?
    private var typeNames: [UInt32: String] = [:]
    /// Statements in turn: one's answer is read before the next is sent.
    private var tail: Task<Void, Never>?

    func connect(_ connection: SQLConnection) async throws -> String {
        self.connection = connection
        let socket = try await Self.open(connection)
        self.socket = socket
        let started = try await Self.startup(socket, connection)
        backend = started.backend
        let names = try await run("SELECT oid, typname FROM pg_type", maxRows: 1_000_000)
        for row in names.rows {
            if let oid = row[0].flatMap({ UInt32($0) }), let name = row[1] { typeNames[oid] = name }
        }
        return "PostgreSQL \(started.version)"
    }

    func close() async {
        if let socket {
            try? await socket.write(PGMessage.make("X"))
            await socket.close()
        }
        socket = nil
    }

    func tree() async throws -> [SQLSession.Schema] {
        let rows = try await run("""
            SELECT table_schema, table_name, table_type FROM information_schema.tables
            WHERE table_schema NOT IN ('pg_catalog', 'information_schema') AND table_schema NOT LIKE 'pg_toast%'
            ORDER BY table_schema = 'public' DESC, table_schema, table_name
            """, maxRows: 1_000_000).rows
        return SQLText.group(rows.map { ($0[0] ?? "", $0[1] ?? "", $0[2] == "VIEW" ? .view : .table) })
    }

    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo] {
        try await run("""
            SELECT c.column_name, c.data_type, c.udt_name, c.is_nullable, c.column_default,
                   EXISTS (SELECT 1 FROM information_schema.table_constraints t
                           JOIN information_schema.key_column_usage k USING (constraint_schema, constraint_name)
                           WHERE t.constraint_type = 'PRIMARY KEY' AND k.table_schema = c.table_schema
                             AND k.table_name = c.table_name AND k.column_name = c.column_name)
            FROM information_schema.columns c WHERE c.table_schema = $1 AND c.table_name = $2 ORDER BY c.ordinal_position
            """, parameters: [schema, table], maxRows: 100_000).rows.map { row in
            let type = row[1] == "USER-DEFINED" || row[1] == "ARRAY" ? row[2] : row[1]
            return .init(name: row[0] ?? "", type: type ?? "", nullable: row[3] == "YES", default: row[4], primaryKey: row[5] == "true")
        }
    }

    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo] {
        try await run("""
            SELECT i.relname, ix.indisunique, ix.indisprimary, pg_get_indexdef(ix.indexrelid)
            FROM pg_index ix JOIN pg_class t ON t.oid = ix.indrelid JOIN pg_class i ON i.oid = ix.indexrelid
            JOIN pg_namespace n ON n.oid = t.relnamespace WHERE n.nspname = $1 AND t.relname = $2 ORDER BY i.relname
            """, parameters: [schema, table], maxRows: 100_000).rows.map { row in
            let definition = row[3] ?? ""
            let columns = definition.range(of: " USING ").map { String(definition[$0.upperBound...]) } ?? definition
            return .init(name: row[0] ?? "", columns: columns, unique: row[1] == "true", primary: row[2] == "true")
        }
    }

    func query(_ sql: String, maxRows: Int) async throws -> SQLResult {
        try await run(sql, maxRows: maxRows)
    }

    nonisolated func page(_ schema: String, _ table: String, _ page: SQLSession.Page) -> String {
        let clauses = SQLText.clauses(filter: page.filter, orderBy: page.orderBy)
        return "SELECT * FROM \(Self.name(schema, table))\(clauses.filter)\(clauses.orderBy) LIMIT \(page.limit) OFFSET \(page.offset)"
    }

    nonisolated func count(_ schema: String, _ table: String, filter: String) -> String {
        "SELECT count(*) FROM (SELECT 1 FROM \(Self.name(schema, table))\(SQLText.clauses(filter: filter, orderBy: "").filter) LIMIT \(SQLSession.countLimit + 1)) AS counted"
    }

    func explain(_ sql: String) async throws -> SQLResult {
        try await run("EXPLAIN \(SQLText.statement(sql))", maxRows: 2000)
    }

    static func name(_ schema: String, _ table: String) -> String {
        func quote(_ identifier: String) -> String { "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return "\(quote(schema)).\(quote(table))"
    }

    // MARK: - Running statements

    /// Runs `sql` with `$1`… bound to `parameters`; cancelling the task cancels the statement on the server.
    private func run(_ sql: String, parameters: [String?] = [], maxRows: Int) async throws -> SQLResult {
        guard let socket else { throw SQLFailure("Not connected.") }
        let previous = tail
        let names = typeNames
        let task = Task {
            _ = await previous?.value
            let started = Date.now
            do {
                return try await Self.extended(socket, sql, parameters: parameters, maxRows: maxRows, typeNames: names, started: started)
            } catch let error as PGError where error.code == "42601" && error.message.contains("multiple commands") {
                // Several statements can't be prepared: they run as one simple query, and the last one's rows show.
                return try await Self.simple(socket, sql, maxRows: maxRows, typeNames: names, started: started)
            }
        }
        tail = Task { _ = try? await task.value }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.cancelRunning() }
        }
        try Task.checkCancellation()
        return result
    }

    /// Asks the server, on a connection of its own, to stop what this one runs.
    private func cancelRunning() async {
        guard let connection, let backend, let socket = try? await Self.open(connection) else { return }
        var body = PGWriter()
        body.int32(80_877_102)
        body.int32(backend.pid)
        body.int32(backend.secret)
        try? await socket.write(PGMessage.untyped(body.data))
        await socket.close()
    }

    private static func extended(_ socket: DBSocket, _ sql: String, parameters: [String?], maxRows: Int,
                                 typeNames: [UInt32: String], started: Date) async throws -> SQLResult {
        var parse = PGWriter()
        parse.string("")
        parse.string(sql)
        parse.int16(0)
        var bind = PGWriter()
        bind.string("")
        bind.string("")
        bind.int16(0)
        bind.int16(Int16(parameters.count))
        for parameter in parameters {
            if let parameter {
                let bytes = Data(parameter.utf8)
                bind.int32(Int32(bytes.count))
                bind.bytes(bytes)
            } else {
                bind.int32(-1)
            }
        }
        bind.int16(0)
        var describe = PGWriter()
        describe.byte(UInt8(ascii: "P"))
        describe.string("")
        var execute = PGWriter()
        execute.string("")
        execute.int32(Int32(clamping: maxRows + 1))
        try await socket.write(PGMessage.make("P", parse.data) + PGMessage.make("B", bind.data) + PGMessage.make("D", describe.data)
            + PGMessage.make("E", execute.data) + PGMessage.make("S"))
        var reader = ResultReader(maxRows: maxRows, typeNames: typeNames)
        try await reader.read(socket)
        return try reader.result(started: started)
    }

    private static func simple(_ socket: DBSocket, _ sql: String, maxRows: Int, typeNames: [UInt32: String], started: Date) async throws -> SQLResult {
        var query = PGWriter()
        query.string(sql)
        try await socket.write(PGMessage.make("Q", query.data))
        var reader = ResultReader(maxRows: maxRows, typeNames: typeNames)
        try await reader.read(socket)
        return try reader.result(started: started)
    }

    /// The answers to one Sync or simple query, up to ReadyForQuery; the last statement's rows kept.
    private struct ResultReader {
        let maxRows: Int
        let typeNames: [UInt32: String]
        var columns: [SQLResult.Column] = []
        var types: [UInt32] = []
        var rows: [[String?]] = []
        var tag = ""
        var suspended = false
        var error: PGError?

        init(maxRows: Int, typeNames: [UInt32: String]) {
            self.maxRows = maxRows
            self.typeNames = typeNames
        }

        mutating func read(_ socket: DBSocket) async throws {
            var statementStarted = false
            while true {
                let message = try await PGMessage.read(socket)
                var body = PGReader(message.body)
                switch message.kind {
                case UInt8(ascii: "T"):
                    columns = []
                    types = []
                    rows = []
                    tag = ""
                    statementStarted = true
                    let count = Int(try body.int16())
                    for _ in 0..<count {
                        let name = try body.string()
                        _ = try body.int32()
                        _ = try body.int16()
                        let type = UInt32(bitPattern: try body.int32())
                        _ = try body.int16()
                        _ = try body.int32()
                        _ = try body.int16()
                        columns.append(.init(name: name, type: typeNames[type] ?? String(type)))
                        types.append(type)
                    }
                case UInt8(ascii: "D"):
                    guard rows.count <= maxRows else { continue }
                    let count = Int(try body.int16())
                    var row: [String?] = []
                    row.reserveCapacity(count)
                    for index in 0..<count {
                        let length = Int(try body.int32())
                        guard length >= 0 else {
                            row.append(nil)
                            continue
                        }
                        row.append(Self.cell(try body.bytes(length), type: index < types.count ? types[index] : 0))
                    }
                    rows.append(row)
                case UInt8(ascii: "C"):
                    tag = try body.string()
                    // A statement without rows of its own after one that had them (the simple protocol) shows as itself.
                    if !statementStarted {
                        columns = []
                        types = []
                        rows = []
                    }
                    statementStarted = false
                case UInt8(ascii: "s"):
                    suspended = true
                case UInt8(ascii: "I"):
                    columns = []
                    rows = []
                    tag = ""
                case UInt8(ascii: "E"):
                    error = PGError(fields: message.body)
                case UInt8(ascii: "G"):
                    var fail = PGWriter()
                    fail.string("COPY FROM STDIN isn't supported here.")
                    try await socket.write(PGMessage.make("f", fail.data))
                case UInt8(ascii: "Z"):
                    return
                default:
                    // ParseComplete, BindComplete, NoData, notices, parameter changes, notifications, COPY TO's data.
                    continue
                }
            }
        }

        func result(started: Date) throws -> SQLResult {
            if let error { throw error }
            let command = tag.split(separator: " ").first.map(String.init) ?? ""
            let writes = columns.isEmpty && !command.isEmpty && command != "SELECT"
            let affected = writes ? Int(tag.split(separator: " ").last ?? "") ?? 0 : nil
            return SQLResult(columns: columns, rows: Array(rows.prefix(maxRows)), affected: affected,
                             truncated: suspended || rows.count > maxRows, elapsedMS: Int(Date.now.timeIntervalSince(started) * 1000))
        }

        /// A value as the server writes it; booleans spelt out, long byte strings cut.
        static func cell(_ bytes: Data, type: UInt32) -> String {
            let text = String(decoding: bytes, as: UTF8.self)
            switch type {
            case 16: return text == "t" ? "true" : text == "f" ? "false" : text
            case 17 where text.count > 2 + 128: return String(text.prefix(2 + 128)) + "…"
            default: return text
            }
        }
    }

    // MARK: - Connecting

    static func open(_ connection: SQLConnection) async throws -> DBSocket {
        let socket = DBSocket(host: connection.host, port: connection.port ?? 5432, verifiesCertificate: false)
        guard connection.ssl == true else { return socket }
        var request = PGWriter()
        request.int32(80_877_103)
        try await socket.write(PGMessage.untyped(request.data))
        guard try await socket.readByte() == UInt8(ascii: "S") else {
            await socket.close()
            throw SQLFailure("\(connection.host) doesn't take TLS connections.")
        }
        await socket.startTLS()
        return socket
    }

    static func startup(_ socket: DBSocket, _ connection: SQLConnection) async throws -> (version: String, backend: (pid: Int32, secret: Int32)?) {
        var body = PGWriter()
        body.int32(196_608)
        var parameters = [("user", connection.user), ("application_name", "AI Studio"), ("client_encoding", "UTF8")]
        if !connection.database.isEmpty { parameters.append(("database", connection.database)) }
        for (name, value) in parameters {
            body.string(name)
            body.string(value)
        }
        body.byte(0)
        try await socket.write(PGMessage.untyped(body.data))
        var version = ""
        var backend: (pid: Int32, secret: Int32)?
        var scram: DBSCRAM?
        while true {
            let message = try await PGMessage.read(socket)
            var reader = PGReader(message.body)
            switch message.kind {
            case UInt8(ascii: "R"):
                switch try reader.int32() {
                case 0: continue
                case 3:
                    var password = PGWriter()
                    password.string(connection.password)
                    try await socket.write(PGMessage.make("p", password.data))
                case 5:
                    let salt = try reader.bytes(4)
                    let inner = md5Hex(Data((connection.password + connection.user).utf8))
                    var password = PGWriter()
                    password.string("md5" + md5Hex(Data(inner.utf8) + salt))
                    try await socket.write(PGMessage.make("p", password.data))
                case 10:
                    var mechanisms: [String] = []
                    while let name = try? reader.string(), !name.isEmpty { mechanisms.append(name) }
                    guard mechanisms.contains("SCRAM-SHA-256") else {
                        throw SQLFailure("The server signs in with \(mechanisms.joined(separator: ", ")), which AI Studio doesn't speak yet.")
                    }
                    let client = DBSCRAM(hash: .sha256, user: "", password: connection.password)
                    scram = client
                    var initial = PGWriter()
                    initial.string("SCRAM-SHA-256")
                    let first = Data(client.first.utf8)
                    initial.int32(Int32(first.count))
                    initial.bytes(first)
                    try await socket.write(PGMessage.make("p", initial.data))
                case 11:
                    guard var client = scram else { throw SQLFailure("The server's SCRAM came out of turn.") }
                    let final = try client.final(for: String(decoding: message.body.dropFirst(4), as: UTF8.self))
                    scram = client
                    try await socket.write(PGMessage.make("p", Data(final.utf8)))
                case 12:
                    guard let client = scram, client.verify(String(decoding: message.body.dropFirst(4), as: UTF8.self)) else {
                        throw SQLFailure("The server couldn't prove it knows the password.")
                    }
                case let code:
                    throw SQLFailure("The server signs in a way AI Studio doesn't speak yet (\(code)).")
                }
            case UInt8(ascii: "S"):
                if try reader.string() == "server_version" { version = try reader.string() }
            case UInt8(ascii: "K"):
                backend = (try reader.int32(), try reader.int32())
            case UInt8(ascii: "E"):
                throw PGError(fields: message.body)
            case UInt8(ascii: "Z"):
                return (version, backend)
            default:
                continue
            }
        }
    }

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// An ErrorResponse: the message, with the detail and hint the server gave.
struct PGError: LocalizedError, Sendable {
    let code: String
    let message: String

    init(fields: Data) {
        var values: [UInt8: String] = [:]
        var reader = PGReader(fields)
        while let kind = try? reader.byte(), kind != 0, let value = try? reader.string() { values[kind] = value }
        code = values[UInt8(ascii: "C")] ?? ""
        message = [values[UInt8(ascii: "M")], values[UInt8(ascii: "D")], values[UInt8(ascii: "H")].map { "Hint: \($0)" }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    var errorDescription: String? { message }
}

enum PGMessage {
    static func make(_ kind: Character, _ body: Data = Data()) -> Data {
        var data = Data([kind.asciiValue!])
        data.append(untyped(body))
        return data
    }

    /// A body with its length first, as the startup, TLS and cancel requests go.
    static func untyped(_ body: Data) -> Data {
        var writer = PGWriter()
        writer.int32(Int32(body.count + 4))
        writer.bytes(body)
        return writer.data
    }

    static func read(_ socket: DBSocket) async throws -> (kind: UInt8, body: Data) {
        let head = try await socket.read(5)
        var reader = PGReader(head.dropFirst())
        let length = Int(try reader.int32())
        guard length >= 4 else { throw SQLFailure("The server sent a message that isn't one.") }
        return (head[head.startIndex], try await socket.read(length - 4))
    }
}

struct PGWriter {
    private(set) var data = Data()

    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func bytes(_ value: Data) { data.append(value) }

    mutating func int16(_ value: Int16) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func int32(_ value: Int32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func string(_ value: String) {
        data.append(Data(value.utf8))
        data.append(0)
    }
}

struct PGReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else { throw SQLFailure("The server's message ended early.") }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    mutating func byte() throws -> UInt8 { try take(1).first! }
    mutating func bytes(_ count: Int) throws -> Data { Data(try take(count)) }

    mutating func int16() throws -> Int16 {
        let bytes = try take(2)
        return Int16(bitPattern: UInt16(bytes[bytes.startIndex]) << 8 | UInt16(bytes[bytes.startIndex + 1]))
    }

    mutating func int32() throws -> Int32 {
        Int32(bitPattern: try take(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    mutating func string() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else { throw SQLFailure("The server's message ended early.") }
        defer { offset = end + 1 }
        return String(decoding: data[offset..<end], as: UTF8.self)
    }
}
