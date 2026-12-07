import CryptoKit
import Foundation
import Security

/// MySQL and MariaDB over their own protocol: TLS asked for in the handshake when the connection wants it, the
/// password as the server's plugin asks (caching_sha2_password, mysql_native_password), statements through the text
/// protocol, read until there are enough rows and the rest stopped on the server with KILL QUERY, as a cancelled one is.
actor MySQLDriver: SQLDriver {
    private var link: MySQLLink?
    private var connection: SQLConnection?
    private var thread: UInt32 = 0
    /// Statements in turn: one's answer is read, and any KILL it needed has landed, before the next is sent.
    private var tail: Task<Void, Never>?

    func connect(_ connection: SQLConnection) async throws -> String {
        self.connection = connection
        let opened = try await MySQLLink.open(connection)
        link = opened.link
        thread = opened.thread
        let version = try await run("SELECT VERSION()", maxRows: 1).rows.first?.first ?? ""
        return "MySQL \(version ?? "")"
    }

    func close() async {
        if let link {
            try? await link.send(Data([0x01]), sequence: 0)
            await link.socket.close()
        }
        link = nil
    }

    func tree() async throws -> [SQLSession.Schema] {
        let rows = try await run("""
            SELECT table_schema, table_name, table_type FROM information_schema.tables
            WHERE table_schema NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')
            ORDER BY table_schema = DATABASE() DESC, table_schema, table_name
            """, maxRows: 1_000_000).rows
        return SQLText.group(rows.map { ($0[0] ?? "", $0[1] ?? "", $0[2] == "VIEW" ? .view : .table) })
    }

    func columns(_ schema: String, _ table: String) async throws -> [SQLSession.ColumnInfo] {
        try await run("""
            SELECT column_name, column_type, is_nullable, column_default, column_key
            FROM information_schema.columns WHERE table_schema = \(Self.literal(schema)) AND table_name = \(Self.literal(table))
            ORDER BY ordinal_position
            """, maxRows: 100_000).rows.map { row in
            .init(name: row[0] ?? "", type: row[1] ?? "", nullable: row[2] == "YES", default: row[3], primaryKey: row[4] == "PRI")
        }
    }

    func indexes(_ schema: String, _ table: String) async throws -> [SQLSession.IndexInfo] {
        try await run("""
            SELECT index_name, GROUP_CONCAT(column_name ORDER BY seq_in_index), MIN(non_unique) = 0
            FROM information_schema.statistics WHERE table_schema = \(Self.literal(schema)) AND table_name = \(Self.literal(table))
            GROUP BY index_name ORDER BY index_name
            """, maxRows: 100_000).rows.map { row in
            .init(name: row[0] ?? "", columns: row[1] ?? "", unique: row[2] == "1", primary: row[0] == "PRIMARY")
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
        "SELECT COUNT(*) FROM (SELECT 1 FROM \(Self.name(schema, table))\(SQLText.clauses(filter: filter, orderBy: "").filter) LIMIT \(SQLSession.countLimit + 1)) AS counted"
    }

    func explain(_ sql: String) async throws -> SQLResult {
        try await run("EXPLAIN \(SQLText.statement(sql))", maxRows: 2000)
    }

    static func name(_ schema: String, _ table: String) -> String {
        func quote(_ identifier: String) -> String { "`" + identifier.replacingOccurrences(of: "`", with: "``") + "`" }
        return "\(quote(schema)).\(quote(table))"
    }

    /// A string as SQL whatever the server's escaping mode: its bytes in hex, read as UTF-8.
    static func literal(_ text: String) -> String {
        "CONVERT(X'\(Data(text.utf8).map { String(format: "%02X", $0) }.joined())' USING utf8mb4)"
    }

    // MARK: - Running statements

    private func run(_ sql: String, maxRows: Int) async throws -> SQLResult {
        guard let link else { throw SQLFailure("Not connected.") }
        let previous = tail
        let killer = Killer(connection: connection, thread: thread)
        let task = Task {
            _ = await previous?.value
            return try await Self.execute(link, sql, maxRows: maxRows, killer: killer)
        }
        tail = Task { _ = try? await task.value }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await killer.kill() }
        }
        try Task.checkCancellation()
        return result
    }

    /// Stops the connection's statement from a connection of its own, once.
    actor Killer {
        let connection: SQLConnection?
        let thread: UInt32
        private var killing: Task<Void, Never>?
        private(set) var killed = false

        init(connection: SQLConnection?, thread: UInt32) {
            self.connection = connection
            self.thread = thread
        }

        func kill() async {
            if killing == nil {
                killed = true
                let connection = connection, thread = thread
                killing = Task {
                    guard let connection, let other = try? await MySQLLink.open(connection) else { return }
                    _ = try? await MySQLDriver.execute(other.link, "KILL QUERY \(thread)", maxRows: 0, killer: nil)
                    try? await other.link.send(Data([0x01]), sequence: 0)
                    await other.link.socket.close()
                }
            }
            await killing?.value
        }
    }

    static func execute(_ link: MySQLLink, _ sql: String, maxRows: Int, killer: Killer?) async throws -> SQLResult {
        let started = Date.now
        try await link.send([0x03] + Data(sql.utf8), sequence: 0)
        var columns: [SQLResult.Column] = []
        var rows: [[String?]] = []
        var hadRows = false
        var affected: Int?
        var truncated = false
        var failure: (any Error)?
        while true {
            var packet = try await link.receive()
            switch packet.first {
            case 0x00:
                var reader = MyReader(packet.dropFirst())
                affected = Int(try reader.lengthEncoded() ?? 0)
                _ = try reader.lengthEncoded()
                let status = try reader.uint16()
                if status & 0x08 != 0 { continue }
            case 0xFF:
                let error = await Self.failure(MySQLError(packet), truncated: truncated, killer: killer)
                if failure == nil { failure = error }
            case 0xFB:
                // LOAD DATA LOCAL asks for a file: none is given.
                try await link.send(Data(), sequence: await link.sequence)
                continue
            default:
                var reader = MyReader(packet)
                let count = Int(try reader.lengthEncoded() ?? 0)
                var set: [SQLResult.Column] = []
                var types: [(type: UInt8, binary: Bool)] = []
                for _ in 0..<count {
                    let definition = try MyColumn(try await link.receive())
                    set.append(.init(name: definition.name, type: MyColumn.typeName(definition.type)))
                    types.append((definition.type, definition.charset == 63))
                }
                if !link.deprecatesEOF { _ = try await link.receive() }
                var setRows: [[String?]] = []
                var status: UInt16 = 0
                while true {
                    packet = try await link.receive()
                    if packet.first == 0xFE, packet.count < 0xFF_FFFF, (link.deprecatesEOF || packet.count < 9) {
                        var reader = MyReader(packet.dropFirst())
                        if link.deprecatesEOF {
                            _ = try reader.lengthEncoded()
                            _ = try reader.lengthEncoded()
                        } else {
                            _ = try reader.uint16()
                        }
                        status = (try? reader.uint16()) ?? 0
                        break
                    }
                    if packet.first == 0xFF {
                        let error = await Self.failure(MySQLError(packet), truncated: truncated, killer: killer)
                if failure == nil { failure = error }
                        break
                    }
                    guard setRows.count < maxRows else {
                        if !truncated, let killer {
                            truncated = true
                            // Enough: the statement is stopped on the server rather than read to its end.
                            Task { await killer.kill() }
                        }
                        continue
                    }
                    var reader = MyReader(packet)
                    var row: [String?] = []
                    row.reserveCapacity(count)
                    for index in 0..<count {
                        guard let value = try reader.lengthEncodedBytes() else {
                            row.append(nil)
                            continue
                        }
                        let binary = types[index].binary && MyColumn.isBytes(types[index].type)
                        row.append(binary ? SQLText.hex(value) : String(decoding: value, as: UTF8.self))
                    }
                    setRows.append(row)
                }
                columns = set
                rows = setRows
                hadRows = true
                if failure == nil, status & 0x08 != 0 { continue }
            }
            break
        }
        if let killer, truncated { await killer.kill() }
        if let failure { throw failure }
        if hadRows {
            return SQLResult(columns: columns, rows: rows, affected: nil, truncated: truncated, elapsedMS: Int(Date.now.timeIntervalSince(started) * 1000))
        }
        return SQLResult(columns: [], rows: [], affected: affected ?? 0, truncated: false, elapsedMS: Int(Date.now.timeIntervalSince(started) * 1000))
    }
}

extension MySQLDriver {
    /// An error ending a statement: none when it was stopped for having enough rows, a cancellation when stopped
    /// because its task was cancelled.
    static func failure(_ error: MySQLError, truncated: Bool, killer: Killer?) async -> (any Error)? {
        guard error.code == 1317 else { return error }
        if truncated { return nil }
        return await killer?.killed == true ? CancellationError() : error
    }
}

struct MySQLError: LocalizedError, Sendable {
    let code: Int
    let message: String

    init(_ packet: Data) {
        var reader = MyReader(packet.dropFirst())
        code = Int((try? reader.uint16()) ?? 0)
        var rest = reader.rest
        if rest.first == UInt8(ascii: "#") { rest = rest.dropFirst(6) }
        message = String(decoding: rest, as: UTF8.self)
    }

    var errorDescription: String? { message }
}

/// One MySQL connection's packets: a 3-byte length and a sequence number each, long payloads split and joined.
final class MySQLLink: Sendable {
    let socket: DBSocket
    let deprecatesEOF: Bool
    private let state = Sequence()

    private actor Sequence {
        var value: UInt8 = 0
        func set(_ value: UInt8) { self.value = value }
    }

    init(socket: DBSocket, deprecatesEOF: Bool) {
        self.socket = socket
        self.deprecatesEOF = deprecatesEOF
    }

    /// The sequence number the next packet sent goes with.
    var sequence: UInt8 {
        get async { await state.value }
    }

    func send(_ payload: Data, sequence: UInt8) async throws {
        var data = Data()
        var number = sequence
        var rest = payload[...]
        repeat {
            let chunk = rest.prefix(0xFF_FFFF)
            rest = rest.dropFirst(chunk.count)
            data.append(contentsOf: [UInt8(chunk.count & 0xFF), UInt8(chunk.count >> 8 & 0xFF), UInt8(chunk.count >> 16), number])
            data.append(chunk)
            number &+= 1
            if chunk.count < 0xFF_FFFF { break }
        } while true
        await state.set(number)
        try await socket.write(data)
    }

    func receive() async throws -> Data {
        var payload = Data()
        while true {
            let head = try await socket.read(4)
            let length = Int(head[head.startIndex]) | Int(head[head.startIndex + 1]) << 8 | Int(head[head.startIndex + 2]) << 16
            await state.set(head[head.startIndex + 3] &+ 1)
            payload.append(try await socket.read(length))
            if length < 0xFF_FFFF { return payload }
        }
    }

    /// Connected and signed in, with the server's thread id for KILL.
    static func open(_ connection: SQLConnection) async throws -> (link: MySQLLink, thread: UInt32) {
        let socket = DBSocket(host: connection.host, port: connection.port ?? 3306, verifiesCertificate: false)
        do {
            return try await handshake(socket, connection)
        } catch {
            await socket.close()
            throw error
        }
    }

    private static func handshake(_ socket: DBSocket, _ connection: SQLConnection) async throws -> (link: MySQLLink, thread: UInt32) {
        let greeting = try await MySQLLink(socket: socket, deprecatesEOF: false).receive()
        if greeting.first == 0xFF { throw MySQLError(greeting) }
        var reader = MyReader(greeting)
        guard try reader.byte() == 10 else { throw SQLFailure("\(connection.host) doesn't speak MySQL's protocol 10.") }
        _ = try reader.string()
        let thread = try reader.uint32()
        var nonce = try reader.bytes(8)
        _ = try reader.byte()
        var serverCapabilities = UInt32(try reader.uint16())
        _ = try reader.byte()
        _ = try reader.uint16()
        serverCapabilities |= UInt32(try reader.uint16()) << 16
        let nonceLength = Int(try reader.byte())
        _ = try reader.bytes(10)
        if serverCapabilities & Capability.secureConnection != 0 {
            nonce += try reader.bytes(max(13, nonceLength - 8)).prefix(12)
        }
        var plugin = serverCapabilities & Capability.pluginAuth != 0 ? (try? reader.string()) ?? "" : "mysql_native_password"
        if plugin.isEmpty { plugin = "mysql_native_password" }

        var capabilities = Capability.longPassword | Capability.longFlag | Capability.protocol41 | Capability.transactions
            | Capability.secureConnection | Capability.multiStatements | Capability.multiResults | Capability.psMultiResults
            | Capability.pluginAuth | Capability.lengthEncodedAuth | Capability.deprecateEOF
        capabilities &= serverCapabilities | Capability.longPassword
        if !connection.database.isEmpty { capabilities |= Capability.connectWithDB }
        let secure = connection.ssl == true
        var sequence: UInt8 = 1
        let link = MySQLLink(socket: socket, deprecatesEOF: capabilities & Capability.deprecateEOF != 0)
        var head = MyWriter()
        head.uint32(capabilities | (secure ? Capability.ssl : 0))
        head.uint32(16 * 1024 * 1024)
        head.byte(45)
        head.bytes(Data(count: 23))
        if secure {
            guard serverCapabilities & Capability.ssl != 0 else { throw SQLFailure("\(connection.host) doesn't take TLS connections.") }
            try await link.send(head.data, sequence: sequence)
            sequence += 1
            await socket.startTLS()
        }
        var response = head
        response.string(connection.user)
        let answer = try scramble(plugin: plugin, password: connection.password, nonce: nonce)
        response.lengthEncoded(UInt64(answer.count))
        response.bytes(answer)
        if !connection.database.isEmpty { response.string(connection.database) }
        response.string(plugin)
        try await link.send(response.data, sequence: sequence)

        // Public key retrieval only for a server on this Mac, where no one stands between.
        let local = ["127.0.0.1", "localhost", "::1"].contains(connection.host)
        while true {
            let packet = try await link.receive()
            switch packet.first {
            case 0x00:
                return (link, thread)
            case 0xFF:
                throw MySQLError(packet)
            case 0xFE:
                var switching = MyReader(packet.dropFirst())
                plugin = try switching.string()
                nonce = Data(switching.rest)
                if nonce.last == 0 { nonce = nonce.dropLast() }
                try await link.send(try scramble(plugin: plugin, password: connection.password, nonce: nonce, secure: secure), sequence: await link.sequence)
            case 0x01:
                let data = packet.dropFirst()
                if data.first == 0x03 { continue }
                if data.first == 0x04 {
                    if secure {
                        try await link.send(Data(connection.password.utf8) + [0], sequence: await link.sequence)
                    } else if local {
                        try await link.send(Data([0x02]), sequence: await link.sequence)
                    } else {
                        throw SQLFailure("This MySQL server wants the password over TLS: turn TLS on for it.")
                    }
                    continue
                }
                // The server's public key, asked for above.
                let password = Array(Data(connection.password.utf8) + [0])
                let mixed = Data(password.enumerated().map { $0.element ^ nonce[nonce.startIndex + $0.offset % nonce.count] })
                try await link.send(try encrypt(mixed, pem: String(decoding: data, as: UTF8.self)), sequence: await link.sequence)
            default:
                throw SQLFailure("MySQL's sign-in sent something unexpected.")
            }
        }
    }

    static func scramble(plugin: String, password: String, nonce: Data, secure: Bool = false) throws -> Data {
        guard !password.isEmpty else { return Data() }
        let bytes = Data(password.utf8)
        switch plugin {
        case "mysql_native_password":
            let one = Data(Insecure.SHA1.hash(data: bytes))
            let two = Data(Insecure.SHA1.hash(data: one))
            let three = Data(Insecure.SHA1.hash(data: nonce + two))
            return Data(zip(one, three).map { $0 ^ $1 })
        case "caching_sha2_password":
            let one = Data(SHA256.hash(data: bytes))
            let two = Data(SHA256.hash(data: one))
            let three = Data(SHA256.hash(data: two + nonce))
            return Data(zip(one, three).map { $0 ^ $1 })
        case "mysql_clear_password" where secure:
            return bytes + [0]
        default:
            throw SQLFailure("The server signs in with \(plugin), which AI Studio doesn't speak yet.")
        }
    }

    /// RSA-OAEP with the server's key, as caching_sha2_password's full sign-in without TLS wants it.
    static func encrypt(_ data: Data, pem: String) throws -> Data {
        let base64 = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64) else { throw SQLFailure("The server's public key isn't readable.") }
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData((DER.rsaPublicKey(fromSPKI: der) ?? der) as CFData, attributes as CFDictionary, &error),
              let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, data as CFData, &error)
        else { throw SQLFailure("The password couldn't be sealed with the server's key.") }
        return encrypted as Data
    }

    enum Capability {
        static let longPassword: UInt32 = 0x1
        static let longFlag: UInt32 = 0x4
        static let connectWithDB: UInt32 = 0x8
        static let protocol41: UInt32 = 0x200
        static let ssl: UInt32 = 0x800
        static let transactions: UInt32 = 0x2000
        static let secureConnection: UInt32 = 0x8000
        static let multiStatements: UInt32 = 0x10000
        static let multiResults: UInt32 = 0x20000
        static let psMultiResults: UInt32 = 0x40000
        static let pluginAuth: UInt32 = 0x80000
        static let lengthEncodedAuth: UInt32 = 0x200000
        static let deprecateEOF: UInt32 = 0x100_0000
    }
}

/// The RSA key inside a SubjectPublicKeyInfo, which is what the Security framework takes.
enum DER {
    static func rsaPublicKey(fromSPKI data: Data) -> Data? {
        var bytes = Array(data)[...]
        func element() -> (tag: UInt8, body: ArraySlice<UInt8>)? {
            guard bytes.count >= 2 else { return nil }
            let tag = bytes.removeFirst()
            var length = Int(bytes.removeFirst())
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count <= 4, bytes.count >= count else { return nil }
                length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                bytes = bytes.dropFirst(count)
            }
            guard bytes.count >= length else { return nil }
            defer { bytes = bytes.dropFirst(length) }
            return (tag, bytes.prefix(length))
        }
        guard let outer = element(), outer.tag == 0x30 else { return nil }
        bytes = outer.body
        guard element()?.tag == 0x30, let key = element(), key.tag == 0x03, key.body.first == 0 else { return nil }
        return Data(key.body.dropFirst())
    }
}

struct MyColumn {
    let name: String
    let charset: UInt16
    let type: UInt8

    init(_ packet: Data) throws {
        var reader = MyReader(packet)
        for _ in 0..<4 { _ = try reader.lengthEncodedBytes() }
        name = String(decoding: try reader.lengthEncodedBytes() ?? Data(), as: UTF8.self)
        _ = try reader.lengthEncodedBytes()
        _ = try reader.lengthEncoded()
        charset = try reader.uint16()
        _ = try reader.uint32()
        type = try reader.byte()
    }

    /// Strings and blobs, whose binary ones show as hex; numbers have the binary character set too.
    static func isBytes(_ type: UInt8) -> Bool {
        [15, 16, 249, 250, 251, 252, 253, 254, 255].contains(type)
    }

    static func typeName(_ code: UInt8) -> String {
        let names: [UInt8: String] = [
            0: "decimal", 1: "tinyint", 2: "smallint", 3: "int", 4: "float", 5: "double", 6: "null", 7: "timestamp", 8: "bigint",
            9: "mediumint", 10: "date", 11: "time", 12: "datetime", 13: "year", 15: "varchar", 16: "bit", 245: "json", 246: "decimal",
            247: "enum", 248: "set", 249: "tinyblob", 250: "mediumblob", 251: "longblob", 252: "blob", 253: "varchar", 254: "char", 255: "geometry"
        ]
        return names[code] ?? String(code)
    }
}

struct MyWriter {
    private(set) var data = Data()

    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func bytes(_ value: Data) { data.append(value) }

    mutating func uint32(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func string(_ value: String) {
        data.append(Data(value.utf8))
        data.append(0)
    }

    mutating func lengthEncoded(_ value: UInt64) {
        switch value {
        case ..<251: data.append(UInt8(value))
        case ..<0x1_0000: data.append(0xFC); withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) }
        case ..<0x100_0000: data.append(0xFD); withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0.prefix(3)) }
        default: data.append(0xFE); withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
    }
}

struct MyReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var rest: Data { data[offset...] }

    private mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else { throw SQLFailure("MySQL's packet ended early.") }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    private mutating func little(_ count: Int) throws -> UInt64 {
        try take(count).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    mutating func byte() throws -> UInt8 { try take(1).first! }
    mutating func bytes(_ count: Int) throws -> Data { Data(try take(count)) }
    mutating func uint16() throws -> UInt16 { UInt16(try little(2)) }
    mutating func uint32() throws -> UInt32 { UInt32(try little(4)) }

    mutating func string() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else { throw SQLFailure("MySQL's packet ended early.") }
        defer { offset = end + 1 }
        return String(decoding: data[offset..<end], as: UTF8.self)
    }

    /// A length-encoded integer; nil for 0xFB, which is NULL in a row.
    mutating func lengthEncoded() throws -> UInt64? {
        let first = try byte()
        switch first {
        case 0xFB: return nil
        case 0xFC: return try little(2)
        case 0xFD: return try little(3)
        case 0xFE: return try little(8)
        default: return UInt64(first)
        }
    }

    mutating func lengthEncodedBytes() throws -> Data? {
        guard let length = try lengthEncoded() else { return nil }
        return try bytes(Int(length))
    }
}
