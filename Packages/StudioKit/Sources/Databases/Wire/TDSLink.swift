import Foundation
import Network

/// One signed-in SQL Server session: batches sent, their tokens read, a running one stopped with ATTENTION.
actor TDSLink {
    let socket: TDSSocket
    private var packetSize = 4096
    private var packetID: UInt8 = 1
    /// The transaction the server says is open, sent with each batch as it requires.
    private var transaction = [UInt8](repeating: 0, count: 8)
    private var input: [UInt8] = []
    private var position = 0

    /// The batch being read, and whether ATTENTION has gone out for it.
    private var running: Int?
    private var attended = false
    private var cancelled: Set<Int> = []

    private init(socket: TDSSocket) {
        self.socket = socket
    }

    /// Connects (encrypted when the server can), signs in and returns the session.
    static func open(_ connection: SQLConnection, timeout: TimeInterval = 15) async throws -> TDSLink {
        let port = connection.port ?? 1433
        var socket = TDSSocket(host: connection.host, port: port, timeout: timeout, encrypt: true)
        do {
            try await socket.open()
        } catch {
            await socket.close()
            guard Self.isUnencrypted(error) else { throw TDSSocket.explain(error, host: connection.host, port: port) }
            if connection.ssl == true {
                throw SQLFailure("\(connection.host) can't encrypt the connection: the server has no certificate. Turn TLS off to connect without it.")
            }
            socket = TDSSocket(host: connection.host, port: port, timeout: timeout, encrypt: false)
            do {
                try await socket.open()
            } catch {
                await socket.close()
                throw TDSSocket.explain(error, host: connection.host, port: port)
            }
        }
        let link = TDSLink(socket: socket)
        do {
            try await link.signIn(connection)
        } catch {
            await socket.close()
            throw error
        }
        return link
    }

    private static func isUnencrypted(_ error: any Error) -> Bool {
        (error as? NWError) == TDSSocket.unencrypted
    }

    private func signIn(_ connection: SQLConnection) async throws {
        try await send(0x10, TDS.login(user: connection.user, password: connection.password, database: connection.database,
                                       server: connection.host, packetSize: packetSize))
        var failure: TDSError?
        var signedIn = false
        while true {
            let token = try await byte()
            switch token {
            case 0xAD:
                signedIn = true
                try await skip(Int(try await uint16()))
            case 0xAE:
                // Feature acknowledgements, none asked for: id, length, data until 0xFF.
                while try await byte() != 0xFF { try await skip(Int(try await uint32())) }
            case 0xFD, 0xFE, 0xFF:
                let status = try await done().status
                if status & 0x01 == 0 {
                    if let failure { throw failure }
                    guard signedIn else { throw SQLFailure("SQL Server didn't accept the sign-in.") }
                    return
                }
            default:
                if let error = try await common(token), failure == nil { failure = error }
            }
        }
    }

    // MARK: - Batches

    /// Stops batch `id` if it is the one being read; one not started yet won't start.
    func attention(_ id: Int) async {
        guard running == id else {
            cancelled.insert(id)
            return
        }
        guard !attended else { return }
        attended = true
        try? await socket.write(TDS.header(0x06, last: true, payload: 0))
    }

    /// Runs `sql`, keeping at most `maxRows` rows of its last result set; past them the batch is stopped.
    func execute(_ id: Int, _ sql: String, maxRows: Int) async throws -> SQLResult {
        if cancelled.remove(id) != nil { throw CancellationError() }
        let started = Date.now
        running = id
        attended = false
        defer { running = nil }
        let headers: [UInt8] = TDS.le(UInt32(22)) + TDS.le(UInt32(18)) + TDS.le(UInt16(2)) + transaction + TDS.le(UInt32(1))
        try await send(0x01, headers + TDS.utf16(sql))

        var columns: [SQLResult.Column] = []
        var rows: [[String?]] = []
        var setTypes: [TDSType] = []
        var setColumns: [SQLResult.Column] = []
        var setRows: [[String?]] = []
        var inSet = false
        var hadRows = false
        var affected = 0
        var truncated = false
        var failure: TDSError?
        var stoppedByUs = false
        while true {
            let token = try await byte()
            switch token {
            case 0x81:
                let count = Int(try await uint16())
                setTypes = []
                setColumns = []
                setRows = []
                if count != 0xFFFF {
                    for _ in 0..<count {
                        let type = try await column()
                        setTypes.append(type.type)
                        setColumns.append(.init(name: type.name, type: type.type.name))
                    }
                }
                inSet = true
            case 0xD1, 0xD2:
                var nulls: [UInt8] = []
                if token == 0xD2 { nulls = try await bytes((setTypes.count + 7) / 8) }
                var row: [String?] = []
                row.reserveCapacity(setTypes.count)
                for (index, type) in setTypes.enumerated() {
                    if token == 0xD2, nulls[index / 8] & (1 << (index % 8)) != 0 {
                        row.append(nil)
                    } else {
                        row.append(try await value(type))
                    }
                }
                if setRows.count < maxRows {
                    setRows.append(row)
                } else if !truncated {
                    // Enough: the rest isn't wanted, and the server stops sending it.
                    truncated = true
                    stoppedByUs = !attended
                    if !attended {
                        attended = true
                        try await socket.write(TDS.header(0x06, last: true, payload: 0))
                    }
                }
            case 0xFD, 0xFE, 0xFF:
                let done = try await done()
                if inSet {
                    columns = setColumns
                    rows = setRows
                    hadRows = true
                    inSet = false
                } else if done.status & 0x10 != 0, token != 0xFE {
                    affected += done.count
                }
                if done.status & 0x20 != 0 || (done.status & 0x01 == 0 && !attended) {
                    let elapsed = Int(Date.now.timeIntervalSince(started) * 1000)
                    if attended && !stoppedByUs { throw CancellationError() }
                    if let failure { throw failure }
                    if hadRows || inSet {
                        return SQLResult(columns: columns, rows: rows, affected: nil, truncated: truncated, elapsedMS: elapsed)
                    }
                    return SQLResult(columns: [], rows: [], affected: affected, truncated: false, elapsedMS: elapsed)
                }
            default:
                if let error = try await common(token), failure == nil { failure = error }
            }
        }
    }

    /// The tokens any answer may carry; an error is returned for the caller to throw at the end.
    private func common(_ token: UInt8) async throws -> TDSError? {
        switch token {
        case 0xAA, 0xAB:
            let length = Int(try await uint16())
            let body = try await bytes(length)
            guard token == 0xAA, body.count >= 8 else { return nil }
            let number = Int(TDSValue.int(body[0..<4], as: Int32.self))
            let chars = Int(TDSValue.int(body[6..<8], as: UInt16.self))
            let message = TDS.string(utf16: body[8..<min(body.count, 8 + chars * 2)])
            return TDSError(number: number, message: message)
        case 0xE3:
            let body = try await bytes(Int(try await uint16()))
            guard let type = body.first else { return nil }
            switch type {
            case 4:
                let length = Int(body.count > 1 ? body[1] : 0)
                if let size = Int(TDS.string(utf16: body.dropFirst(2).prefix(length * 2))), size >= 512 { packetSize = size }
            case 8:
                if body.count >= 10, body[1] == 8 { transaction = Array(body[2..<10]) }
            case 9, 10, 11, 17:
                transaction = [UInt8](repeating: 0, count: 8)
            default:
                break
            }
            return nil
        case 0x79:
            try await skip(4)
        case 0xA9, 0xA4, 0xA5, 0xED:
            try await skip(Int(try await uint16()))
        case 0xE4:
            try await skip(Int(try await uint32()))
        case 0xAC:
            // A procedure's output parameter: read past it.
            try await skip(2)
            try await skip(Int(try await byte()) * 2)
            try await skip(1)
            let type = try await typeInfo(userType: try await uint32(), table: false)
            _ = try await value(type)
        default:
            throw SQLFailure(String(format: "SQL Server sent token 0x%02X, which AI Studio doesn't read.", token))
        }
        return nil
    }

    private func done() async throws -> (status: UInt16, count: Int) {
        let status = try await uint16()
        _ = try await uint16()
        let count = try await uint64()
        return (status, Int(clamping: count))
    }

    // MARK: - Columns and values

    private func column() async throws -> (name: String, type: TDSType) {
        let userType = try await uint32()
        let type = try await typeInfo(userType: userType, table: true)
        let name = TDS.string(utf16: try await bytes(Int(try await byte()) * 2))
        return (name, type)
    }

    private func typeInfo(userType: UInt32, table: Bool) async throws -> TDSType {
        if table { _ = try await uint16() }  // flags, in COLMETADATA only
        var type = TDSType(code: try await byte())
        type.userType = userType
        switch type.code {
        case _ where TDSType.fixed[type.code] != nil:
            type.length = TDSType.fixed[type.code] ?? 0
        case 0x24, 0x26, 0x68, 0x6D, 0x6E, 0x6F, 0x2F, 0x27, 0x2D, 0x25:
            type.length = Int(try await byte())
        case 0x37, 0x3F, 0x6A, 0x6C:
            type.length = Int(try await byte())
            type.precision = try await byte()
            type.scale = try await byte()
        case 0x28:
            break
        case 0x29, 0x2A, 0x2B:
            type.scale = try await byte()
        case 0xA5, 0xAD:
            type.length = Int(try await uint16())
            type.plp = type.length == 0xFFFF
        case 0xA7, 0xAF, 0xE7, 0xEF:
            type.length = Int(try await uint16())
            type.plp = type.length == 0xFFFF
            type.encoding = TDSType.encoding(collation: try await bytes(5))
        case 0x23, 0x63, 0x22:
            type.length = Int(try await uint32())
            if type.code != 0x22 { type.encoding = TDSType.encoding(collation: try await bytes(5)) }
            if table {
                for _ in 0..<Int(try await byte()) { try await skip(Int(try await uint16()) * 2) }
            }
        case 0x62:
            type.length = Int(try await uint32())
        case 0xF1:
            type.plp = true
            if try await byte() == 1 {
                try await skip(Int(try await byte()) * 2)
                try await skip(Int(try await byte()) * 2)
                try await skip(Int(try await uint16()) * 2)
            }
        case 0xF0:
            type.plp = true
            type.length = Int(try await uint16())
            try await skip(Int(try await byte()) * 2)
            try await skip(Int(try await byte()) * 2)
            type.udtName = TDS.string(utf16: try await bytes(Int(try await byte()) * 2))
            try await skip(Int(try await uint16()) * 2)
        default:
            throw SQLFailure(String(format: "SQL Server sent a column of type 0x%02X, which AI Studio doesn't read.", type.code))
        }
        return type
    }

    /// The most of one value kept for the grid; the rest is read past.
    private static let keep = 1 << 20

    private func value(_ type: TDSType) async throws -> String? {
        if type.plp {
            let total = try await uint64()
            if total == .max { return nil }
            var data: [UInt8] = []
            while true {
                let chunk = Int(try await uint32())
                if chunk == 0 { break }
                let room = max(0, Self.keep - data.count)
                if room > 0 { data += try await bytes(min(room, chunk)) }
                if chunk > room { try await skip(chunk - room) }
            }
            return TDSValue.format(type, data)
        }
        if type.isLong {
            let pointer = Int(try await byte())
            if pointer == 0 { return nil }
            try await skip(pointer + 8)
            let length = Int(try await uint32())
            let kept = min(length, Self.keep)
            let data = try await bytes(kept)
            try await skip(length - kept)
            return TDSValue.format(type, data)
        }
        if let fixed = TDSType.fixed[type.code] {
            return type.code == 0x1F ? nil : TDSValue.format(type, try await bytes(fixed))
        }
        switch type.code {
        case 0xA5, 0xAD, 0xA7, 0xAF, 0xE7, 0xEF:
            let length = Int(try await uint16())
            return length == 0xFFFF ? nil : TDSValue.format(type, try await bytes(length))
        case 0x62:
            let length = Int(try await uint32())
            if length == 0 { return nil }
            return try await variant(length)
        default:
            let length = Int(try await byte())
            return length == 0 ? nil : TDSValue.format(type, try await bytes(length))
        }
    }

    /// sql_variant: the base type, its properties, then the value.
    private func variant(_ length: Int) async throws -> String {
        let base = try await byte()
        let properties = Int(try await byte())
        let header = try await bytes(properties)
        let data = try await bytes(length - 2 - properties)
        var type = TDSType(code: base)
        type.length = data.count
        switch base {
        case 0x37, 0x3F, 0x6A, 0x6C:
            if header.count >= 2 { type.precision = header[0]; type.scale = header[1] }
        case 0x29, 0x2A, 0x2B:
            type.scale = header.first ?? 7
        case 0xA7, 0xAF:
            type.encoding = TDSType.encoding(collation: Array(header.prefix(5)))
        default:
            break
        }
        return TDSValue.format(type, data)
    }

    // MARK: - Packets

    private func send(_ type: UInt8, _ payload: [UInt8]) async throws {
        var message = Data()
        var offset = 0
        let room = packetSize - 8
        repeat {
            let size = min(room, payload.count - offset)
            message += TDS.header(type, last: offset + size == payload.count, payload: size, id: packetID)
            message += payload[offset..<offset + size]
            packetID &+= 1
            offset += size
        } while offset < payload.count
        try await socket.write(message)
    }

    /// At least `count` unread bytes of the message, packets read as needed.
    private func need(_ count: Int) async throws {
        while input.count - position < count {
            let header = try await socket.read(8)
            let length = Int(header[2]) << 8 | Int(header[3])
            guard length >= 8 else { throw SQLFailure("SQL Server sent a broken packet.") }
            let payload = try await socket.read(length - 8)
            if position == input.count {
                input = payload
            } else {
                input.removeFirst(position)
                input += payload
            }
            position = 0
        }
    }

    private func bytes(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        try await need(count)
        defer { position += count }
        return Array(input[position..<position + count])
    }

    private func skip(_ count: Int) async throws {
        var left = count
        while left > 0 {
            if position == input.count { try await need(1) }
            let step = min(left, input.count - position)
            position += step
            left -= step
        }
    }

    private func byte() async throws -> UInt8 {
        try await need(1)
        defer { position += 1 }
        return input[position]
    }

    private func uint16() async throws -> UInt16 { try await number() }
    private func uint32() async throws -> UInt32 { try await number() }
    private func uint64() async throws -> UInt64 { try await number() }

    private func number<T: FixedWidthInteger>() async throws -> T {
        let size = MemoryLayout<T>.size
        try await need(size)
        defer { position += size }
        return TDSValue.int(input[position..<position + size], as: T.self)
    }

    func close() async {
        await socket.close()
    }
}
