import CryptoKit
import dnssd
import Foundation

/// A MongoDB connection string, as the drivers read one.
public struct MongoURI: Sendable, Equatable {
    public var hosts: [(host: String, port: Int)]
    public var user = ""
    public var password = ""
    public var database = ""
    public var options: [String: String] = [:]
    public var srv = false

    public static func == (lhs: MongoURI, rhs: MongoURI) -> Bool {
        lhs.hosts.map { "\($0.host):\($0.port)" } == rhs.hosts.map { "\($0.host):\($0.port)" } && lhs.user == rhs.user
            && lhs.password == rhs.password && lhs.database == rhs.database && lhs.options == rhs.options && lhs.srv == rhs.srv
    }

    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let schemes = ["mongodb://": false, "mongodb+srv://": true]
        guard let scheme = schemes.keys.first(where: { trimmed.lowercased().hasPrefix($0) }) else {
            throw MongoError(code: 0, message: "A MongoDB connection string starts with mongodb:// or mongodb+srv://.")
        }
        srv = schemes[scheme]!
        var rest = String(trimmed.dropFirst(scheme.count))
        if let query = rest.firstIndex(of: "?") {
            for pair in rest[rest.index(after: query)...].split(whereSeparator: { $0 == "&" || $0 == ";" }) {
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if parts.count == 2 { options[parts[0].lowercased()] = parts[1] }
            }
            rest = String(rest[..<query])
        }
        if let at = rest.lastIndex(of: "@") {
            let credentials = rest[..<at]
            rest = String(rest[rest.index(after: at)...])
            let parts = credentials.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? String($0) }
            user = parts[0]
            password = parts.count > 1 ? parts[1] : ""
        }
        if let slash = rest.firstIndex(of: "/") {
            database = String(rest[rest.index(after: slash)...]).removingPercentEncoding ?? ""
            rest = String(rest[..<slash])
        }
        hosts = try rest.split(separator: ",").map { item in
            var host = String(item)
            var port = 27017
            if host.hasPrefix("[") , let close = host.firstIndex(of: "]") {
                let after = host[host.index(after: close)...]
                if after.hasPrefix(":") { port = Int(after.dropFirst()) ?? 27017 }
                host = String(host[host.index(after: host.startIndex)..<close])
            } else if let colon = host.lastIndex(of: ":") {
                guard let value = Int(host[host.index(after: colon)...]) else { throw MongoError(code: 0, message: "\(item) has a port that isn't one.") }
                port = value
                host = String(host[..<colon])
            }
            return (host.removingPercentEncoding ?? host, port)
        }
        guard !hosts.isEmpty else { throw MongoError(code: 0, message: "The connection string names no host.") }
        if srv, hosts.count != 1 { throw MongoError(code: 0, message: "A mongodb+srv:// string names one host.") }
    }

    /// Who and where, for the sidebar: `user@host:port/database`, the first host with how many more; no password.
    public var place: String {
        guard let first = hosts.first else { return "" }
        var text = first.host
        if !srv, first.port != 27017 {
            if text.contains(":") { text = "[\(text)]" }
            text += ":\(first.port)"
        }
        if hosts.count > 1 { text += " +\(hosts.count - 1)" }
        if !user.isEmpty { text = "\(user)@\(text)" }
        if !database.isEmpty { text += "/\(database)" }
        return text
    }

    func flag(_ name: String) -> Bool? {
        options[name.lowercased()].map { $0.lowercased() == "true" }
    }

    var usesTLS: Bool { flag("tls") ?? flag("ssl") ?? srv }
    var checksCertificate: Bool { !(flag("tlsInsecure") ?? flag("tlsAllowInvalidCertificates") ?? false) }
    var authSource: String { options["authsource"] ?? (database.isEmpty ? "admin" : database) }
    var direct: Bool { flag("directConnection") ?? false }
}

public struct MongoError: LocalizedError, Sendable {
    public let code: Int
    public let message: String
    public var codeName = ""
    public var errorDescription: String? { message }
}

/// One TCP connection to one MongoDB server, speaking OP_MSG.
actor MongoConnection {
    let host: String
    let port: Int
    private let socket: DBSocket
    private var requestID: Int32 = 0
    private(set) var hello: BSON.Document = [:]

    init(host: String, port: Int, tls: Bool, verifiesCertificate: Bool) async {
        self.host = host
        self.port = port
        socket = DBSocket(host: host, port: port, timeout: 30, verifiesCertificate: verifiesCertificate)
        if tls { await socket.startTLS() }
    }

    func close() async { await socket.close() }

    /// Runs a command; an answer with `ok: 0` is thrown.
    func run(_ command: BSON.Document, database: String) async throws -> BSON.Document {
        var body = command
        body["$db"] = .string(database)
        requestID &+= 1
        var message = Data()
        let document = body.encoded()
        BSON.append(Int32(16 + 4 + 1 + document.count), to: &message)
        BSON.append(requestID, to: &message)
        BSON.append(Int32(0), to: &message)
        BSON.append(Int32(2013), to: &message)
        BSON.append(UInt32(0), to: &message)
        message.append(0)
        message.append(document)
        try await socket.write(message)
        let head = try await socket.read(16)
        var reader = BSONReader(head)
        let length = Int(try reader.little(Int32.self))
        _ = try reader.little(Int32.self)
        _ = try reader.little(Int32.self)
        let opcode = try reader.little(Int32.self)
        let payload = try await socket.read(length - 16)
        guard opcode == 2013 else { throw MongoError(code: 0, message: "\(host) answered in a way AI Studio doesn't read (opcode \(opcode)).") }
        var flagsReader = BSONReader(payload)
        let flags = try flagsReader.little(UInt32.self)
        var answer: BSON.Document?
        var sequences: [(String, [BSON])] = []
        // Sections: kind 0 is the body, kind 1 a sequence of documents; a checksum may close the message.
        var parser = BSONReader(Data(payload.dropFirst(4).dropLast(flags & 1 != 0 ? 4 : 0)))
        while !parser.isAtEnd {
            let kind: UInt8 = try parser.little(UInt8.self)
            if kind == 0 {
                answer = try parser.document()
            } else {
                let size = Int(try parser.little(Int32.self))
                let section = try parser.take(size - 4)
                var inner = BSONReader(section)
                let name = try inner.cstring()
                var items: [BSON] = []
                while !inner.isAtEnd { items.append(.document(try inner.document())) }
                sequences.append((name, items))
            }
        }
        guard var result = answer else { throw MongoError(code: 0, message: "\(host) sent an answer without a body.") }
        for (name, items) in sequences { result[name] = .array(items) }
        if result["ok"]?.number != 1 {
            var error = MongoError(code: result["code"]?.int ?? 0, message: result["errmsg"]?.stringValue ?? "The command failed.")
            error.codeName = result["codeName"]?.stringValue ?? ""
            throw error
        }
        return result
    }

    /// `hello`, which says what the server is; the sign-in mechanisms for `user` when asked.
    func greet(user: String?) async throws -> BSON.Document {
        var command: BSON.Document = [
            "hello": .int32(1),
            "client": .document(["application": .document(["name": .string("AI Studio")]),
                                 "driver": .document(["name": .string("ai-studio"), "version": .string("1")]),
                                 "os": .document(["type": .string("Darwin")])])
        ]
        if let user { command["saslSupportedMechs"] = .string(user) }
        do {
            hello = try await run(command, database: "admin")
        } catch let error as MongoError where error.code == 59 {
            command.fields[0] = ("isMaster", .int32(1))
            hello = try await run(command, database: "admin")
        }
        return hello
    }

    func authenticate(user: String, password: String, source: String, mechanism: String?) async throws {
        let offered = hello["saslSupportedMechs"]?.array?.compactMap(\.stringValue) ?? []
        let chosen = mechanism ?? (offered.isEmpty || offered.contains("SCRAM-SHA-256") ? "SCRAM-SHA-256" : "SCRAM-SHA-1")
        let hash: DBSCRAM.Hash
        let secret: String
        switch chosen {
        case "SCRAM-SHA-256":
            hash = .sha256
            secret = password
        case "SCRAM-SHA-1":
            hash = .sha1
            secret = Insecure.MD5.hash(data: Data("\(user):mongo:\(password)".utf8)).map { String(format: "%02x", $0) }.joined()
        default:
            throw MongoError(code: 0, message: "AI Studio signs in to MongoDB with SCRAM; \(chosen) isn't supported yet.")
        }
        var scram = DBSCRAM(hash: hash, user: user, password: secret)
        var reply = try await run([
            "saslStart": .int32(1), "mechanism": .string(chosen), "payload": .binary(subtype: 0, data: Data(scram.first.utf8)),
            "autoAuthorize": .int32(1), "options": .document(["skipEmptyExchange": .bool(true)])
        ], database: source)
        guard case .binary(_, let first)? = reply["payload"] else { throw MongoError(code: 0, message: "The server's SCRAM answer isn't readable.") }
        let final = try scram.final(for: String(decoding: first, as: UTF8.self))
        reply = try await run([
            "saslContinue": .int32(1), "conversationId": reply["conversationId"] ?? .int32(1), "payload": .binary(subtype: 0, data: Data(final.utf8))
        ], database: source)
        guard case .binary(_, let last)? = reply["payload"], scram.verify(String(decoding: last, as: UTF8.self)) else {
            throw MongoError(code: 0, message: "The server couldn't prove it knows the password.")
        }
        while reply["done"]?.boolValue != true {
            reply = try await run([
                "saslContinue": .int32(1), "conversationId": reply["conversationId"] ?? .int32(1), "payload": .binary(subtype: 0, data: Data())
            ], database: source)
        }
    }
}

/// SRV and TXT records, as `mongodb+srv://` needs them, through the system's resolver.
enum MongoDNS {
    struct Record: Sendable {
        let data: Data
    }

    static func query(_ name: String, type: Int) async throws -> [Data] {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try lookUp(name, type: type) })
            }
        }
    }

    private final class Box {
        var records: [Data] = []
        var error: DNSServiceErrorType = 0
        var more = true
    }

    private static func lookUp(_ name: String, type: Int) throws -> [Data] {
        let box = Box()
        var reference: DNSServiceRef?
        let context = Unmanaged.passUnretained(box).toOpaque()
        let callback: DNSServiceQueryRecordReply = { _, flags, _, error, _, _, _, length, data, _, context in
            let box = Unmanaged<Box>.fromOpaque(context!).takeUnretainedValue()
            if error != kDNSServiceErr_NoError {
                box.error = error
            } else if let data {
                box.records.append(Data(bytes: data, count: Int(length)))
            }
            box.more = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
        }
        let status = DNSServiceQueryRecord(&reference, 0, 0, name, UInt16(type), UInt16(kDNSServiceClass_IN), callback, context)
        guard status == kDNSServiceErr_NoError, let reference else { throw MongoError(code: 0, message: "\(name) couldn't be looked up (\(status)).") }
        defer { DNSServiceRefDeallocate(reference) }
        let descriptor = DNSServiceRefSockFD(reference)
        let deadline = Date.now.addingTimeInterval(10)
        repeat {
            var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            if poll(&waiting, 1, 1000) > 0 {
                DNSServiceProcessResult(reference)
                if box.error != 0 || (!box.records.isEmpty && !box.more) { break }
            }
        } while Date.now < deadline
        if box.records.isEmpty {
            throw MongoError(code: 0, message: box.error != 0 ? "\(name) has no such record (\(box.error))." : "\(name) didn't answer in time.")
        }
        return box.records
    }

    /// The hosts behind `_mongodb._tcp.<host>`, which must share its domain.
    static func hosts(for host: String) async throws -> [(host: String, port: Int)] {
        let records = try await query("_mongodb._tcp.\(host)", type: Int(kDNSServiceType_SRV))
        let domain = host.split(separator: ".").dropFirst().joined(separator: ".")
        return try records.map { data in
            guard data.count > 6 else { throw MongoError(code: 0, message: "An SRV record for \(host) isn't readable.") }
            let port = Int(data[data.startIndex + 4]) << 8 | Int(data[data.startIndex + 5])
            var labels: [String] = []
            var index = data.startIndex + 6
            while index < data.endIndex {
                let length = Int(data[index])
                index += 1
                if length == 0 { break }
                labels.append(String(decoding: data[index..<min(index + length, data.endIndex)], as: UTF8.self))
                index += length
            }
            let target = labels.joined(separator: ".")
            guard target.hasSuffix("." + domain) else { throw MongoError(code: 0, message: "\(target) isn't in \(domain), so it isn't trusted.") }
            return (target, port)
        }
    }

    /// The options a TXT record adds: authSource, replicaSet, loadBalanced.
    static func options(for host: String) async -> [String: String] {
        guard let records = try? await query(host, type: Int(kDNSServiceType_TXT)) else { return [:] }
        var options: [String: String] = [:]
        for data in records {
            var index = data.startIndex
            var text = ""
            while index < data.endIndex {
                let length = Int(data[index])
                index += 1
                text += String(decoding: data[index..<min(index + length, data.endIndex)], as: UTF8.self)
                index += length
            }
            for pair in text.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2, ["authsource", "replicaset", "loadbalanced"].contains(parts[0].lowercased()) {
                    options[parts[0].lowercased()] = parts[1]
                }
            }
        }
        return options
    }
}

/// A MongoDB deployment through one connection to the server that takes writes — the primary of a replica set, a
/// mongos, or the one server named — signed in, reconnected after a cancelled command closed it.
actor MongoClient {
    private var uri: MongoURI
    private var connection: MongoConnection?
    private var tail: Task<Void, Never>?
    private(set) var hello: BSON.Document = [:]

    init(_ uri: MongoURI) {
        self.uri = uri
    }

    func connect() async throws -> BSON.Document {
        if uri.srv {
            let seed = uri.hosts[0].host
            uri.hosts = try await MongoDNS.hosts(for: seed)
            for (name, value) in await MongoDNS.options(for: seed) where uri.options[name] == nil { uri.options[name] = value }
        }
        _ = try await connected()
        return hello
    }

    func close() async {
        await connection?.close()
        connection = nil
    }

    private func open(_ host: String, _ port: Int) async throws -> MongoConnection {
        let connection = await MongoConnection(host: host, port: port, tls: uri.usesTLS, verifiesCertificate: uri.checksCertificate)
        do {
            let user = uri.user.isEmpty ? nil : "\(uri.authSource).\(uri.user)"
            _ = try await connection.greet(user: user)
            return connection
        } catch {
            await connection.close()
            throw error
        }
    }

    private func connected() async throws -> MongoConnection {
        if let connection { return connection }
        var problems: [String] = []
        var primary: String?
        for (host, port) in uri.hosts {
            do {
                let candidate = try await open(host, port)
                let hello = await candidate.hello
                if uri.direct || uri.hosts.count == 1 && uri.options["replicaset"] == nil && hello["setName"] == nil
                    || hello["isWritablePrimary"]?.boolValue == true || hello["ismaster"]?.boolValue == true || hello["msg"] == .string("isdbgrid") {
                    return try await adopt(candidate)
                }
                primary = primary ?? hello["primary"]?.stringValue
                await candidate.close()
            } catch {
                problems.append("\(host):\(port): \(error.localizedDescription)")
            }
        }
        if let primary {
            let parts = primary.split(separator: ":")
            let candidate = try await open(String(parts[0]), parts.count > 1 ? Int(parts[1]) ?? 27017 : 27017)
            return try await adopt(candidate)
        }
        throw MongoError(code: 0, message: problems.isEmpty ? "No server of the replica set takes writes now." : problems.joined(separator: "\n"))
    }

    private func adopt(_ candidate: MongoConnection) async throws -> MongoConnection {
        if !uri.user.isEmpty {
            do {
                try await candidate.authenticate(user: uri.user, password: uri.password, source: uri.authSource, mechanism: uri.options["authmechanism"])
            } catch {
                await candidate.close()
                throw error
            }
        }
        hello = await candidate.hello
        connection = candidate
        return candidate
    }

    /// Runs a command in turn with the others; a cancelled one closes the connection, which stops it on the server.
    func run(_ command: BSON.Document, database: String) async throws -> BSON.Document {
        let previous = tail
        let task = Task {
            _ = await previous?.value
            let connection = try await self.connected()
            do {
                return try await connection.run(command, database: database)
            } catch let error as MongoError {
                throw error
            } catch {
                await self.drop(connection)
                throw error
            }
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { await self.interrupt() }
        }
    }

    private func interrupt() async {
        if let connection { await drop(connection) }
    }

    private func drop(_ dropped: MongoConnection) async {
        guard connection === dropped else { return }
        connection = nil
        await dropped.close()
    }

    /// A cursor's documents up to `limit` (all when nil), the cursor closed after.
    /// The cursor's documents batch by batch, for what may not fit in memory; `body` returning false stops early.
    func eachBatch(_ reply: BSON.Document, database: String, _ body: ([BSON.Document]) async throws -> Bool) async throws {
        guard let cursor = reply["cursor"]?.document else { return }
        var id = cursor["id"] ?? .int64(0)
        let collection = cursor["ns"]?.stringValue.map { String($0.drop { $0 != "." }.dropFirst()) } ?? ""
        var goOn = try await body((cursor["firstBatch"]?.array ?? []).compactMap(\.document))
        while goOn, id.number != 0 {
            let next = try await run(["getMore": id, "collection": .string(collection), "batchSize": .int32(1000)], database: database)
            id = next["cursor"]?.document?["id"] ?? .int64(0)
            goOn = try await body((next["cursor"]?.document?["nextBatch"]?.array ?? []).compactMap(\.document))
        }
        if id.number != 0 {
            _ = try? await run(["killCursors": .string(collection), "cursors": .array([id])], database: database)
        }
    }

    func documents(_ reply: BSON.Document, database: String, limit: Int?) async throws -> [BSON.Document] {
        guard let cursor = reply["cursor"]?.document else { return [] }
        var documents = (cursor["firstBatch"]?.array ?? []).compactMap(\.document)
        var id = cursor["id"] ?? .int64(0)
        let collection = cursor["ns"]?.stringValue.map { String($0.drop { $0 != "." }.dropFirst()) } ?? ""
        while id.number != 0, limit.map({ documents.count < $0 }) ?? true {
            var more: BSON.Document = ["getMore": id, "collection": .string(collection)]
            if let limit { more["batchSize"] = .int32(Int32(clamping: limit - documents.count)) }
            let next = try await run(more, database: database)
            documents += (next["cursor"]?.document?["nextBatch"]?.array ?? []).compactMap(\.document)
            id = next["cursor"]?.document?["id"] ?? .int64(0)
        }
        if id.number != 0 {
            _ = try? await run(["killCursors": .string(collection), "cursors": .array([id])], database: database)
        }
        if let limit, documents.count > limit { documents.removeLast(documents.count - limit) }
        return documents
    }
}
